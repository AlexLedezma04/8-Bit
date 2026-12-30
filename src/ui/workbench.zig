//! The whole window: places the panels, draws them, and routes input. A key
//! goes to the open menu or prompt, else to the focused panel, else to the
//! key bindings. A click gives its panel focus. Each dock has a tab bar of
//! its panels, and its edge can be dragged. Prompts that commands ask for
//! are opened here. While no file is open the editor area shows what to do
//! next, and the recent folders while no folder is open either.
const std = @import("std");
const editor_zig = @import("../editor/editor.zig");
const Editor = editor_zig.Editor;
const Request = editor_zig.Request;
const commands = @import("../editor/commands.zig");
const keymap = @import("../editor/keymap.zig");
const layout = @import("layout.zig");
const Rect = layout.Rect;
const Metrics = layout.Metrics;
const Frame = layout.Frame;
const Canvas = @import("canvas.zig").Canvas;
const panel = @import("panel.zig");
const Panel = panel.Panel;
const Look = panel.Look;
const Handled = panel.Handled;
const theme_zig = @import("theme.zig");
const prompt_zig = @import("widgets/prompt.zig");
const Prompt = prompt_zig.Prompt;
const menu_zig = @import("widgets/menu.zig");
const Menu = menu_zig.Menu;
const Find = @import("../editor/find.zig").Find;
const EditorView = @import("panels/editor_view.zig").EditorView;
const FileTree = @import("panels/file_tree.zig").FileTree;
const GitPanel = @import("panels/git.zig").GitPanel;
const TerminalPanel = @import("panels/terminal.zig").TerminalPanel;
const Welcome = @import("panels/welcome.zig").Welcome;
const tabs = @import("widgets/tabs.zig");
const status_bar = @import("panels/status_bar.zig");
const event = @import("../platform/event.zig");
const Event = event.Event;
const Area = editor_zig.Area;
const SidePanel = editor_zig.SidePanel;

/// Rows scrolled per step of the mouse wheel.
const wheel_rows = 3;

pub const Workbench = struct {
    editor: *Editor,
    theme: theme_zig.Theme = undefined,
    /// The `Shared.version` that `theme` was loaded for.
    theme_version: ?u32 = null,
    prompt: Prompt,
    menu: Menu = .{},
    welcome: Welcome,
    view: EditorView,
    files: FileTree,
    git: GitPanel,
    terminal: TerminalPanel,
    /// The find prompt asks what to replace; Enter then asks for the replacement.
    replacing: bool = false,
    /// Window size in pixels, and pixels per unit of mouse position.
    width: f32 = 800,
    height: f32 = 600,
    density: f32 = 1,
    /// A dock edge being dragged.
    dragging: ?Frame.Edge = null,
    /// The area that got the last mouse down; it gets the moves and the up.
    captured: ?Area = null,
    /// The last key was used, so the text it also types is dropped.
    swallow_text: bool = false,
    /// Where the mouse is, in window pixels, for hover colors.
    mouse: ?[2]f32 = null,
    /// Wheel rows not scrolled yet: x, y.
    wheel_rest: [2]f32 = .{ 0, 0 },

    /// In place, because the panels point into it.
    pub fn init(self: *Workbench, editor: *Editor) void {
        self.* = .{
            .editor = editor,
            .prompt = .init(editor.allocator),
            .welcome = .{ .editor = editor },
            .view = .{ .editor = editor, .menu = &self.menu },
            .files = .{ .editor = editor, .prompt = &self.prompt, .menu = &self.menu },
            .git = .{ .editor = editor, .prompt = &self.prompt },
            .terminal = .{ .editor = editor },
        };
    }

    pub fn deinit(self: *Workbench) void {
        self.git.deinit();
        self.terminal.deinit();
        self.files.deinit();
        self.view.deinit();
        self.prompt.deinit();
    }

    fn metrics(self: *const Workbench) Metrics {
        return .init(self.editor.shared.zoom);
    }

    pub fn frame(self: *const Workbench) Frame {
        const editor = self.editor;
        return .init(
            self.width,
            self.height,
            self.metrics(),
            if (editor.sidebar.shown) editor.sidebar.size else null,
            if (editor.bottom.shown) editor.bottom.size else null,
        );
    }

    fn panelOf(self: *Workbench, area: Area) Panel {
        return switch (area) {
            .sidebar => self.sidePanel(self.editor.sidePanel()),
            .editor => if (self.editor.empty()) .of(Welcome, &self.welcome) else .of(EditorView, &self.view),
            .bottom => .of(TerminalPanel, &self.terminal),
        };
    }

    fn sidePanel(self: *Workbench, which: SidePanel) Panel {
        return switch (which) {
            .files => .of(FileTree, &self.files),
            .git => .of(GitPanel, &self.git),
        };
    }

    const side_panels = std.enums.values(SidePanel);

    /// One tab per sidebar panel, and the index of the one shown. The git
    /// panel, the last one, has no tab outside a repository.
    fn sideTabs(self: *Workbench, items: *[side_panels.len]tabs.Item) struct { []const tabs.Item, usize } {
        for (side_panels, items) |which, *item| item.* = .{
            .title = switch (which) {
                .files => "Files",
                .git => "Git",
            },
            .closable = false,
        };
        const count = if (self.editor.git.ready()) side_panels.len else side_panels.len - 1;
        return .{ items[0..count], @backingInt(self.editor.sidePanel()) };
    }

    fn rectOf(target: Frame, area: Area) ?Rect {
        return switch (area) {
            .sidebar => target.sidebar,
            .editor => target.editor,
            .bottom => target.bottom,
        };
    }

    /// Where the panel of an area draws: the sidebar has its tabs on top.
    fn contentOf(self: *const Workbench, target: Frame, area: Area) ?Rect {
        const rect = rectOf(target, area) orelse return null;
        return if (area == .sidebar) rect.splitTop(self.metrics().bar())[1] else rect;
    }

    fn look(self: *Workbench) Look {
        if (self.theme_version != self.editor.shared.version) {
            const editor = self.editor;
            self.theme = theme_zig.load(editor.shared.loader, editor.shared.arena.allocator(), editor.shared.settings.theme, editor);
            self.theme_version = editor.shared.version;
        }
        return .{ .theme = &self.theme, .metrics = self.metrics(), .mouse = self.mouse };
    }

    pub fn draw(self: *Workbench, canvas: Canvas) void {
        const style = self.look();
        const theme = style.theme;
        const target = self.frame();
        canvas.fillRect(.{ .w = self.width, .h = self.height }, theme.background);
        for (std.enums.values(Area)) |area| {
            const rect = rectOf(target, area) orelse continue;
            const focused = self.editor.focus == area;
            canvas.fillRect(rect, if (area == .editor) theme.background else theme.panel);
            const content = self.contentOf(target, area).?;
            const item = self.panelOf(area);
            if (area == .sidebar) {
                var items: [side_panels.len]tabs.Item = undefined;
                const shown, const active = self.sideTabs(&items);
                tabs.draw(canvas, style, rect.splitTop(style.metrics.bar())[0], .dock, shown, active, focused);
            }
            canvas.setClip(content);
            item.draw(canvas, style, content, focused);
            canvas.setClip(null);
        }
        var buffer: [32]u8 = undefined;
        var notes: [3]prompt_zig.Note = undefined;
        self.prompt.draw(canvas, style, target.editor, self.promptNotes(&buffer, &notes, theme));
        status_bar.draw(canvas, style, self.editor.status(), target.status);
        self.menu.draw(canvas, style, self.window());
    }

    fn window(self: *const Workbench) Rect {
        return .{ .w = self.width, .h = self.height };
    }

    /// Every input event goes here while the menu is open.
    fn toMenu(self: *Workbench, ev: Event) Handled {
        switch (ev) {
            .key => |press| {
                self.swallow_text = true;
                return self.fulfil(self.menu.key(press));
            },
            .mouse_down => |mouse| return self.fulfil(self.menu.click(self.metrics(), self.window(), mouse.x, mouse.y)),
            .mouse_move => |mouse| self.menu.mouseMove(self.metrics(), self.window(), mouse.x, mouse.y),
            .mouse_up => self.captured = null,
            else => {},
        }
        return .yes;
    }

    /// Opens a prompt that was asked for. Other requests go to `main.zig`.
    fn fulfil(self: *Workbench, handled: Handled) Handled {
        const request = handled.request orelse return handled;
        if (request != .prompt) return handled;
        self.ask(request.prompt);
        return .yes;
    }

    /// The event with the mouse in drawing pixels.
    fn inPixels(self: *const Workbench, ev: Event) Event {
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

    /// `used` is false when nothing on screen can have changed.
    pub fn handle(self: *Workbench, input: Event) Handled {
        const editor = self.editor;
        const ev = self.inPixels(input);
        if (ev == .mouse_move) self.mouse = .{ ev.mouse_move.x, ev.mouse_move.y };
        if (self.menu.isOpen()) switch (ev) {
            .key, .text, .mouse_down, .mouse_move, .mouse_up, .wheel => return self.toMenu(ev),
            else => {},
        };
        switch (ev) {
            .quit => return self.run(.quit),
            .redraw, .wake => {},
            .focus => |gained| if (gained) {
                editor.diskChanged();
                return .{ .request = editor.checkDisk() };
            },
            .key => |press| return self.onKey(press),
            // A key's own text comes before its release. Later text, such as
            // ó from a dead key, has no key press and must not be swallowed.
            .key_up => {
                self.swallow_text = false;
                return .no;
            },
            .text => |text| if (!self.swallow_text) {
                if (!self.typeInPrompt(text)) return self.toPanel(editor.focus, ev);
            },
            .mouse_down => |mouse| return self.onMouseDown(mouse),
            .mouse_move => |mouse| {
                if (self.dragging) |edge| {
                    editor.dock(if (edge == .sidebar) .sidebar else .bottom).size = self.frame().sizeAt(edge, self.metrics(), mouse.x, mouse.y);
                    return .yes;
                }
                // Without a capture only hover colors change.
                return self.toPanel(self.captured orelse return .yes, ev);
            },
            .mouse_up => {
                self.dragging = null;
                const area = self.captured orelse return .no;
                self.captured = null;
                return self.toPanel(area, ev);
            },
            .wheel => |wheel| {
                var whole = wheel;
                whole.dx, whole.dy = self.wheelRows(wheel);
                if (whole.dx == 0 and whole.dy == 0) return .no;
                if (wheel.mods.ctrl) return self.run(if (whole.dy > 0) .zoom_in else .zoom_out);
                return self.toPanel(self.areaAt(wheel.x, wheel.y) orelse return .no, .{ .wheel = whole });
            },
            .drop_file => |path| editor.open(path),
        }
        return .yes;
    }

    fn onKey(self: *Workbench, press: event.KeyPress) Handled {
        const editor = self.editor;
        const command = keymap.lookup(editor.shared.bindings, press.key, press.mods);
        if (self.prompt.kind) |kind| {
            if (command) |found| if (kind.finds()) {
                if (worksInFind(found)) {
                    self.swallow_text = true;
                    return self.run(found);
                }
            };
            self.swallow_text = command != null or switch (press.key) {
                .enter, .escape, .up, .down => true,
                else => false,
            };
            switch (self.prompt.key(press, editor.shared.bindings)) {
                .editing => self.promptChanged(),
                .cancel => self.endFind(),
                .submit => |text| return self.submitted(kind, text, press.mods.shift),
            }
            return .yes;
        }
        const handled = self.toPanel(editor.focus, .{ .key = press });
        self.swallow_text = handled.used or command != null;
        if (handled.used) return handled;
        return self.run(command orelse return .no);
    }

    /// Runs a command. A prompt it asks for is opened here.
    fn run(self: *Workbench, command: commands.Command) Handled {
        return self.fulfil(.{ .request = commands.run(self.editor, command) });
    }

    /// Commands that work while find or replace is open.
    fn worksInFind(command: commands.Command) bool {
        return switch (command) {
            .find, .replace, .find_next, .find_prev, .replace_all, .toggle_match_case, .toggle_whole_word => true,
            else => false,
        };
    }

    fn ask(self: *Workbench, kind: editor_zig.PromptKind) void {
        const editor = self.editor;
        const find = &editor.find;
        if (!kind.finds()) self.endFind();
        self.replacing = false;
        const label: []const u8, const initial: []const u8 = switch (kind) {
            .find, .replace => blk: {
                const needle = find.begin(editor.doc());
                editor.afterEdit();
                if (kind == .find or needle.len == 0) {
                    self.replacing = kind == .replace;
                    break :blk .{ if (self.replacing) "Replace:" else "Find:", needle };
                }
                break :blk .{ "Replace with:", find.replacement.items };
            },
            .goto_line => .{ "Go to line:", "" },
            .language => .{ "Language:", "" },
            .new_file, .new_folder, .rename, .branch => unreachable,
        };
        const choices = if (kind == .language) editor.shared.language_names else &.{};
        self.prompt.open(if (self.replacing) .find else kind, label, initial, choices) catch {};
    }

    /// Find follows the text of its prompt as it is typed.
    fn promptChanged(self: *Workbench) void {
        const editor = self.editor;
        switch (self.prompt.kind orelse return) {
            .find => {
                editor.find.setNeedle(editor.doc(), self.prompt.text());
                editor.afterEdit();
            },
            .replace => editor.find.setReplacement(self.prompt.text()),
            else => {},
        }
    }

    fn submitted(self: *Workbench, kind: editor_zig.PromptKind, text: []const u8, shift: bool) Handled {
        const editor = self.editor;
        switch (kind) {
            .new_file, .new_folder, .rename => self.files.submit(kind, text),
            .find => {
                if (!self.replacing) return self.run(if (shift) .find_prev else .find_next);
                self.ask(.replace);
            },
            .replace => return self.run(.replace_next),
            .goto_line => editor.gotoLine(text),
            .language => editor.setLanguage(text),
            .branch => editor.git.createBranch(text),
        }
        return .yes;
    }

    /// Stops highlighting matches once find and replace are closed.
    fn endFind(self: *Workbench) void {
        if (!self.editor.find.shown) return;
        self.editor.find.shown = false;
        self.editor.afterEdit();
    }

    fn closePrompt(self: *Workbench) void {
        self.prompt.close();
        self.endFind();
    }

    /// "3 of 12" for find and replace, and the options.
    fn promptNotes(self: *Workbench, buffer: []u8, notes: *[3]prompt_zig.Note, theme: *const theme_zig.Theme) []const prompt_zig.Note {
        const kind = self.prompt.kind orelse return &.{};
        if (!kind.finds()) return &.{};
        const find = &self.editor.find;
        const count = find.matches.items.len;
        const counted = if (find.needle.items.len == 0)
            ""
        else if (count == 0)
            "No matches"
        else if (find.selected(self.editor.doc())) |index|
            std.fmt.bufPrint(buffer, "{d} of {d}", .{ index + 1, count }) catch ""
        else
            std.fmt.bufPrint(buffer, "{d} matches", .{count}) catch "";
        notes.* = .{
            .{ .text = counted, .color = theme.line_number_current },
            .{ .text = "Aa", .color = if (find.options.match_case) theme.accent else theme.line_number },
            .{ .text = "W", .color = if (find.options.whole_word) theme.accent else theme.line_number },
        };
        return if (counted.len == 0) notes[1..] else notes;
    }

    fn onMouseDown(self: *Workbench, mouse: event.MouseDown) Handled {
        if (self.prompt.kind != null) self.closePrompt();
        const target = self.frame();
        if (target.edgeAt(mouse.x, mouse.y)) |edge| {
            self.dragging = edge;
            return .yes;
        }
        // The terminal button hides a shown terminal even without focus.
        if (status_bar.terminalButton(self.metrics(), target.status).contains(mouse.x, mouse.y)) {
            if (!self.editor.bottom.shown) return self.run(.toggle_terminal);
            self.editor.toggleDock(.bottom);
            return .yes;
        }
        if (target.sidebar) |rect| {
            const bar = rect.splitTop(self.metrics().bar())[0];
            if (bar.contains(mouse.x, mouse.y)) {
                var items: [side_panels.len]tabs.Item = undefined;
                const shown, const active = self.sideTabs(&items);
                const hit = tabs.hit(bar, self.metrics(), .dock, shown, active, mouse.x, mouse.y);
                if (hit) |found| self.editor.showSide(side_panels[found.index]) else self.editor.focus = .sidebar;
                return .yes;
            }
        }
        const area = self.areaAt(mouse.x, mouse.y) orelse return .no;
        self.editor.focus = area;
        self.captured = area;
        return self.toPanel(area, .{ .mouse_down = mouse });
    }

    fn areaAt(self: *const Workbench, x: f32, y: f32) ?Area {
        const target = self.frame();
        for (std.enums.values(Area)) |area| {
            const content = self.contentOf(target, area) orelse continue;
            if (content.contains(x, y)) return area;
        }
        return null;
    }

    /// Wheel steps as whole rows. Smooth wheels and touchpads send parts of
    /// a step; they add up until they make a row.
    fn wheelRows(self: *Workbench, wheel: event.Wheel) [2]f32 {
        var rows: [2]f32 = undefined;
        for (&self.wheel_rest, &rows, [2]f32{ wheel.dx, wheel.dy }) |*rest, *whole, steps| {
            rest.* += steps * wheel_rows;
            whole.* = @trunc(rest.*);
            rest.* -= whole.*;
        }
        return rows;
    }

    fn toPanel(self: *Workbench, area: Area, ev: Event) Handled {
        const content = self.contentOf(self.frame(), area) orelse return .no;
        return self.fulfil(self.panelOf(area).handle(ev, self.metrics(), content));
    }

    /// The answer to an `ask` request.
    pub fn answer(self: *Workbench, question: editor_zig.Question, choice: editor_zig.Answer) ?Request {
        switch (question) {
            .delete => self.files.confirmDelete(choice == .yes),
            .discard => self.git.confirmDiscard(choice == .yes),
            .save, .reload => return self.editor.answer(choice),
        }
        return null;
    }

    /// Clipboard text after a `paste` request.
    pub fn paste(self: *Workbench, text: []const u8) void {
        if (self.typeInPrompt(text)) return;
        if (self.editor.focus == .bottom) self.terminal.paste(text) else self.editor.paste(text);
    }

    /// Types into the prompt, if it is open.
    fn typeInPrompt(self: *Workbench, text: []const u8) bool {
        if (self.prompt.kind == null) return false;
        self.prompt.typeText(text);
        self.promptChanged();
        return true;
    }

    /// The dock edge being dragged, or under the mouse: it gets a resize cursor.
    pub fn edgeCursor(self: *const Workbench) ?Frame.Edge {
        if (self.dragging) |edge| return edge;
        const at = self.mouse orelse return null;
        return self.frame().edgeAt(at[0], at[1]);
    }
};
