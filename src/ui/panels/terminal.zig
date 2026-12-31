//! The terminal panel of the bottom dock: a tab per terminal, and the screen
//! of the one shown, drawn with `drawText` like the editor. Keys go to the
//! shell except the few that work everywhere. Drag selects, Ctrl+Shift+C
//! copies, Ctrl+Shift+V pastes, the wheel scrolls back, Ctrl+Tab switches.
//! A program that asks for the mouse gets the wheel and the clicks instead;
//! Shift and a drag still selects, as in other terminals.
const std = @import("std");
const utf8 = @import("../../core/utf8.zig");
const editor_zig = @import("../../editor/editor.zig");
const Editor = editor_zig.Editor;
const Request = editor_zig.Request;
const Terminal = @import("../../editor/terminals.zig").Terminal;
const Command = @import("../../editor/commands.zig").Command;
const keymap = @import("../../editor/keymap.zig");
const grid_zig = @import("../../terminal/grid.zig");
const Grid = grid_zig.Grid;
const Session = @import("../../terminal/terminal.zig").Session;
const Cell = grid_zig.Cell;
const layout = @import("../layout.zig");
const Rect = layout.Rect;
const Metrics = layout.Metrics;
const Canvas = @import("../canvas.zig").Canvas;
const panel = @import("../panel.zig");
const Look = panel.Look;
const Handled = panel.Handled;
const tabs = @import("../widgets/tabs.zig");
const theme_zig = @import("../theme.zig");
const Color = theme_zig.Color;
const event = @import("../../platform/event.zig");
const Event = event.Event;

/// A cell of the lines that can be shown: scrollback, then screen.
const Point = struct { line: usize, col: usize };

pub const TerminalPanel = struct {
    editor: *Editor,
    items: std.ArrayList(tabs.Item) = .empty,
    /// The terminal that the scroll and the selection belong to.
    shown_id: u32 = 0,
    /// Rows scrolled back from the bottom.
    offset: usize = 0,
    /// Where a drag started and where it is.
    anchor: ?Point = null,
    head: Point = .{ .line = 0, .col = 0 },
    selecting: bool = false,
    /// The press a program got: the drag and the release are for it too.
    held: ?event.MouseDown = null,
    /// The cell the program was last told of; moves inside it are not sent.
    told: ?[2]usize = null,

    pub fn deinit(self: *TerminalPanel) void {
        self.items.deinit(self.editor.allocator);
    }

    /// The terminal shown. Another one than before starts at the bottom,
    /// with nothing selected.
    fn current(self: *TerminalPanel) ?*Terminal {
        const shown = self.editor.terminals.current() orelse return null;
        if (shown.id != self.shown_id) {
            self.shown_id = shown.id;
            self.typed();
            self.selecting = false;
            self.held = null;
            self.told = null;
        }
        return shown;
    }

    /// The tab bar, and the screen below it.
    fn split(rect: Rect, metrics: Metrics) [2]Rect {
        return rect.splitTop(tabs.height(metrics, .compact));
    }

    /// The tabs leave room for the + button, which comes right after them.
    fn tabsRect(bar: Rect) Rect {
        return .{ .x = bar.x, .y = bar.y, .w = @max(0, bar.w - bar.h), .h = bar.h };
    }

    fn plusButton(self: *TerminalPanel, bar: Rect, metrics: Metrics) Rect {
        const room = tabsRect(bar);
        const x = room.x + tabs.end(room, metrics, .compact, self.tabItems(), self.editor.terminals.active);
        return .{ .x = x, .y = bar.y, .w = bar.h, .h = bar.h - 1 };
    }

    /// A plus in the middle of `button`, in font pixels.
    fn drawPlus(canvas: Canvas, metrics: Metrics, button: Rect, color: Color) void {
        const px = metrics.pixel();
        const arm = 9 * px;
        const x = button.x + @floor((button.w - arm) / 2);
        const y = button.y + @floor((button.h - arm) / 2);
        canvas.fillRect(.{ .x = x, .y = y + 4 * px, .w = arm, .h = px }, color);
        canvas.fillRect(.{ .x = x + 4 * px, .y = y, .w = px, .h = arm }, color);
    }

    fn tabItems(self: *TerminalPanel) []const tabs.Item {
        self.items.clearRetainingCapacity();
        for (self.editor.terminals.list.items) |item| {
            self.items.append(self.editor.allocator, .{ .title = item.name() }) catch break;
        }
        return self.items.items;
    }

    /// Keys that keep their command while a terminal has focus.
    fn passes(command: Command) bool {
        return switch (command) {
            .toggle_terminal, .new_terminal, .focus_sidebar, .show_files, .show_git, .next_pane, .prev_pane, .next_project, .prev_project, .zoom_in, .zoom_out, .zoom_reset, .quit => true,
            else => false,
        };
    }

    pub fn handle(self: *TerminalPanel, ev: Event, metrics: Metrics, rect: Rect) Handled {
        const bar, const area = split(rect, metrics);
        const shown = self.current() orelse return .no;
        const session = &shown.session;
        switch (ev) {
            .key => |press| {
                const mods = press.mods;
                if (mods.ctrl and (mods.shift or press.command) and !mods.alt) switch (press.key) {
                    .char('c') => return .{ .request = self.copy(&session.grid) },
                    .char('v') => return .{ .request = .paste },
                    else => {},
                };
                if (keymap.lookup(self.editor.shared.bindings, press.key, mods)) |command| switch (command) {
                    .next_tab, .prev_tab => {
                        self.editor.terminals.cycle(if (command == .next_tab) 1 else -1);
                        return .yes;
                    },
                    else => if (passes(command)) return .no,
                };
                if (session.ended) {
                    if (press.key == .enter) self.editor.closeTerminal(self.editor.terminals.active);
                    return .yes;
                }
                // Programs know no Command.
                if (press.command) return .yes;
                // A key that types text comes back as text.
                if (!session.key(press)) return .no;
                self.typed();
            },
            .text => |text| if (!session.ended) {
                session.typeText(text);
                self.typed();
            },
            .mouse_down => |mouse| {
                if (self.plusButton(bar, metrics).contains(mouse.x, mouse.y)) {
                    self.editor.openTerminal();
                    return .yes;
                }
                if (tabs.hit(tabsRect(bar), metrics, .compact, self.tabItems(), self.editor.terminals.active, mouse.x, mouse.y)) |hit| {
                    if (hit.close) self.editor.closeTerminal(hit.index) else self.editor.terminals.active = hit.index;
                    return .yes;
                }
                if (!area.contains(mouse.x, mouse.y)) return .yes;
                if (self.programHasMouse(session) and !mouse.mods.shift) {
                    self.letGo(session);
                    self.anchor = null;
                    self.held = mouse;
                    self.told = cellAt(&session.grid, area, metrics, mouse.x, mouse.y);
                    session.mouse(.press, mouse.button, mouse.mods, self.told.?);
                    return .yes;
                }
                if (mouse.button != .left) return .yes;
                self.anchor = self.pointAt(&session.grid, area, metrics, mouse.x, mouse.y);
                self.head = self.anchor.?;
                self.selecting = true;
            },
            .mouse_move => |mouse| {
                if (self.selecting) {
                    if (!mouse.left_down) return .no;
                    self.head = self.pointAt(&session.grid, area, metrics, mouse.x, mouse.y);
                    return .yes;
                }
                if (self.held == null and !(self.programHasMouse(session) and area.contains(mouse.x, mouse.y))) return .no;
                const cell = cellAt(&session.grid, area, metrics, mouse.x, mouse.y);
                if (std.meta.eql(self.told, cell)) return .no;
                self.told = cell;
                if (self.held) |held| session.mouse(.move, held.button, held.mods, cell) else session.mouse(.move, null, .{}, cell);
            },
            .mouse_up => {
                self.letGo(session);
                self.selecting = false;
                if (self.anchor) |anchor| if (std.meta.eql(anchor, self.head)) {
                    self.anchor = null;
                };
            },
            .wheel => |wheel| {
                const rows: isize = @intFromFloat(wheel.dy);
                if (self.programHasMouse(session)) {
                    session.wheel(rows, cellAt(&session.grid, area, metrics, wheel.x, wheel.y));
                    return .yes;
                }
                const offset = @as(isize, @intCast(self.offset)) + rows;
                self.offset = @intCast(std.math.clamp(offset, 0, @as(isize, @intCast(session.grid.scrollbackCount()))));
            },
            else => return .no,
        }
        return .yes;
    }

    /// The program asks for the mouse and its screen is the one shown, not
    /// lines scrolled back to.
    fn programHasMouse(self: *const TerminalPanel, session: *const Session) bool {
        return session.takesMouse() and self.offset == 0;
    }

    /// Tells the program that the button it knows of was let go.
    fn letGo(self: *TerminalPanel, session: *Session) void {
        const held = self.held orelse return;
        self.held = null;
        session.mouse(.release, held.button, held.mods, self.told.?);
    }

    /// Typing shows the bottom again and ends a selection.
    fn typed(self: *TerminalPanel) void {
        self.offset = 0;
        self.anchor = null;
    }

    /// Text arrives after a `paste` request.
    pub fn paste(self: *TerminalPanel, text: []const u8) void {
        const shown = self.current() orelse return;
        if (shown.session.ended) return;
        shown.session.paste(text);
        self.typed();
    }

    /// The first line drawn at the top of the screen.
    fn firstLine(self: *const TerminalPanel, grid: *const Grid) usize {
        return grid.lineCount() - grid.rows - @min(self.offset, grid.scrollbackCount());
    }

    /// The column and row on screen under a pixel, or the nearest.
    fn cellAt(grid: *const Grid, area: Rect, metrics: Metrics, x: f32, y: f32) [2]usize {
        const col: usize = @intFromFloat(@max(0, x - area.x) / metrics.cell);
        const row: usize = @intFromFloat(@max(0, y - area.y) / metrics.row);
        return .{ @min(col, grid.cols - 1), @min(row, grid.rows - 1) };
    }

    /// The column may be one past the last, so a selection can take the
    /// whole line.
    fn pointAt(self: *const TerminalPanel, grid: *const Grid, area: Rect, metrics: Metrics, x: f32, y: f32) Point {
        _, const row = cellAt(grid, area, metrics, x, y);
        const col: usize = @intFromFloat(@max(0, x - area.x) / metrics.cell);
        return .{ .line = @min(self.firstLine(grid) + row, grid.lineCount() - 1), .col = @min(col, grid.cols) };
    }

    /// The selection from its first cell up to, not including, its end.
    fn selection(self: *const TerminalPanel) ?[2]Point {
        const anchor = self.anchor orelse return null;
        const before = anchor.line < self.head.line or (anchor.line == self.head.line and anchor.col <= self.head.col);
        return if (before) .{ anchor, self.head } else .{ self.head, anchor };
    }

    fn selected(range: [2]Point, line: usize, col: usize) bool {
        const after_start = line > range[0].line or (line == range[0].line and col >= range[0].col);
        const before_end = line < range[1].line or (line == range[1].line and col < range[1].col);
        return after_start and before_end;
    }

    /// The selected text, one line per row, for the clipboard.
    fn copy(self: *TerminalPanel, grid: *const Grid) ?Request {
        const range = self.selection() orelse return null;
        const allocator = self.editor.allocator;
        const text = &self.editor.clipboard;
        text.clearRetainingCapacity();
        for (range[0].line..range[1].line + 1) |index| {
            const cells = grid.line(index);
            const first = if (index == range[0].line) @min(range[0].col, cells.len) else 0;
            const end = if (index == range[1].line) @min(range[1].col, cells.len) else cells.len;
            const start = text.items.len;
            for (cells[first..@max(first, end)]) |cell| {
                var buffer: [4]u8 = undefined;
                if (cell.char == Cell.spacer) continue;
                text.appendSlice(allocator, grid.text(cell, &buffer)) catch return null;
            }
            text.shrinkRetainingCapacity(start + std.mem.trimEnd(u8, text.items[start..], " ").len);
            if (index != range[1].line) text.append(allocator, '\n') catch return null;
        }
        text.append(allocator, 0) catch return null;
        return .{ .copy = text.items[0 .. text.items.len - 1 :0] };
    }

    pub fn draw(self: *TerminalPanel, canvas: Canvas, look: Look, rect: Rect, focused: bool) void {
        const metrics = look.metrics;
        const bar, const area = split(rect, metrics);
        const shown = self.current() orelse {
            canvas.drawLabel(rect.x + metrics.cell, rect.y + metrics.row / 2, "No terminal: Ctrl+` starts one", look.theme.line_number);
            return;
        };
        // The strip right of the tabs looks like the rest of the bar.
        const room = tabsRect(bar);
        canvas.fillRect(.{ .x = room.x + room.w, .y = bar.y, .w = bar.w - room.w, .h = bar.h }, look.theme.background);
        canvas.fillRect(.{ .x = room.x + room.w, .y = bar.y + bar.h - 1, .w = bar.w - room.w, .h = 1 }, look.theme.border);
        tabs.draw(canvas, look, room, .compact, self.tabItems(), self.editor.terminals.active, focused);
        const plus = self.plusButton(bar, metrics);
        if (look.hovered(plus)) canvas.fillRect(plus, look.theme.hover);
        drawPlus(canvas, metrics, plus, look.theme.line_number_current);
        const session = &shown.session;
        const cols: u16 = @intCast(std.math.clamp(metrics.cols(area.w), 2, 1000));
        const rows: u16 = @intCast(std.math.clamp(metrics.rows(area.h), 2, 1000));
        session.resize(cols, rows);
        const grid = &session.grid;
        const first = self.firstLine(grid);
        const painter: Painter = .{ .canvas = canvas, .look = look, .area = area, .selection = self.selection() };
        for (0..grid.rows) |row| painter.line(grid, grid.line(first + row), first + row, row);
        const bottom = first + grid.rows == grid.lineCount();
        if (focused and bottom and grid.cursor_visible) painter.cursor(grid);
    }
};

/// Draws the cells of a screen.
const Painter = struct {
    canvas: Canvas,
    look: Look,
    area: Rect,
    selection: ?[2]Point,

    fn cellRect(self: Painter, col: usize, row: usize, cols: usize) Rect {
        return self.look.metrics.cells(self.area, col, row, cols);
    }

    const Colors = struct { fg: Color, bg: Color, underline: bool };

    fn colorsOf(self: Painter, cell: Cell, chosen: bool) Colors {
        const theme = self.look.theme;
        const style = cell.style;
        var fg = self.color(style.fg, theme.text, style.bold);
        var bg = self.color(style.bg, theme.background, false);
        if (style.inverse) std.mem.swap(Color, &fg, &bg);
        if (chosen) bg = theme.selection;
        return .{ .fg = fg, .bg = bg, .underline = style.underline };
    }

    /// Bold makes the first 8 colors bright, as most terminals do.
    fn color(self: Painter, value: grid_zig.Color, default: Color, bold: bool) Color {
        const ansi = &self.look.theme.terminal;
        return switch (value.kind) {
            .default => default,
            .rgb => .rgb(value.value),
            .index => switch (value.value) {
                0...7 => ansi.get(@intCast(value.value + @as(u24, if (bold) 8 else 0))),
                8...15 => ansi.get(@intCast(value.value)),
                // The 6x6x6 color cube, then 24 grays.
                16...231 => blk: {
                    const n = value.value - 16;
                    break :blk .{ .r = cube(n / 36), .g = cube(n / 6 % 6), .b = cube(n % 6) };
                },
                else => blk: {
                    const gray: u8 = @intCast(8 + (value.value - 232) * 10);
                    break :blk .{ .r = gray, .g = gray, .b = gray };
                },
            },
        };
    }

    fn cube(step: u24) u8 {
        return if (step == 0) 0 else @intCast(55 + step * 40);
    }

    /// One line, as runs of cells with the same colors.
    fn line(self: Painter, grid: *const Grid, cells: []const Cell, index: usize, row: usize) void {
        var buffer: [512]u8 = undefined;
        var start: usize = 0;
        while (start < cells.len) {
            const colors = self.colorsOf(cells[start], self.isSelected(index, start));
            var end = start;
            var len: usize = 0;
            // The cell is blank and the wide text before it covers it.
            var covered = false;
            while (end < cells.len) : (end += 1) {
                if (!std.meta.eql(self.colorsOf(cells[end], self.isSelected(index, end)), colors)) break;
                if (covered and cells[end].blank()) {
                    covered = false;
                    continue;
                }
                var bytes: [4]u8 = undefined;
                var part = grid.text(cells[end], &bytes);
                // An emoji is drawn two cells wide, if the second is free.
                var wide = utf8.clusterColumns(part) == 2;
                if (wide and end + 1 < cells.len and !cells[end + 1].blank()) {
                    part = part[0..utf8.decode(part).len];
                    wide = false;
                }
                if (len + part.len > buffer.len) break;
                @memcpy(buffer[len..][0..part.len], part);
                len += part.len;
                covered = wide;
            }
            const rect = self.cellRect(start, row, end - start);
            if (!std.meta.eql(colors.bg, self.look.theme.background)) self.canvas.fillRect(rect, colors.bg);
            const text = std.mem.trimEnd(u8, buffer[0..len], " ");
            if (text.len > 0) self.canvas.drawText(rect.x, rect.y, text, colors.fg);
            if (colors.underline) self.canvas.fillRect(.{ .x = rect.x, .y = rect.y + rect.h - 1, .w = rect.w, .h = 1 }, colors.fg);
            start = end;
        }
    }

    fn isSelected(self: Painter, index: usize, col: usize) bool {
        const range = self.selection orelse return false;
        return TerminalPanel.selected(range, index, col);
    }

    /// A block over the cell, with its character in the background color.
    fn cursor(self: Painter, grid: *const Grid) void {
        const at = grid.cursor;
        const cell = grid.lines[at.y][at.x];
        var bytes: [4]u8 = undefined;
        const text = grid.text(cell, &bytes);
        const rect = self.cellRect(at.x, at.y, utf8.clusterColumns(text));
        self.canvas.fillRect(rect, self.look.theme.cursor);
        if (!cell.blank()) self.canvas.drawText(rect.x, rect.y, text, self.look.theme.background);
    }
};
