//! Wires platform, editor and UI together.
const std = @import("std");
const Window = @import("platform/window.zig").Window;
const Renderer = @import("platform/renderer.zig").Renderer;
const input = @import("platform/input.zig");
const clipboard = @import("platform/clipboard.zig");
const dialog = @import("platform/dialog.zig");
const fs = @import("platform/fs.zig");
const png = @import("platform/png.zig");
const editor_zig = @import("editor/editor.zig");
const Editor = editor_zig.Editor;
const Shared = @import("editor/shared.zig").Shared;
const Request = editor_zig.Request;
const Workbench = @import("ui/workbench.zig").Workbench;

const App = struct {
    window: Window,
    renderer: Renderer,
    shared: Shared,
    editor: Editor,
    workbench: Workbench,
    mailbox: editor_zig.Mailbox,
    quit: bool = false,

    const receive_ms = 10;

    fn draw(self: *App) void {
        var title: [128]u8 = undefined;
        self.window.setTitle(self.editor.title(&title));
        self.window.setCursor(if (self.workbench.edgeCursor()) |edge| switch (edge) {
            .sidebar => .resize_x,
            .bottom => .resize_y,
        } else null);
        const size = self.renderer.outputSize();
        self.renderer.setZoom(self.shared.zoom);
        self.workbench.width = size.w;
        self.workbench.height = size.h;
        self.workbench.density = self.window.pixelDensity();
        self.workbench.draw(self.renderer.canvas());
        self.renderer.present();
    }

    /// Takes what background threads posted, for a moment at most: a
    /// terminal that never stops must not keep the window from drawing and
    /// reading keys. True when something was taken.
    fn receive(self: *App) bool {
        const end = input.now() + receive_ms;
        var taken = false;
        while (self.mailbox.take()) |posted| {
            self.fulfil(self.editor.receive(posted));
            taken = true;
            if (input.now() < end) continue;
            input.wake();
            break;
        }
        return taken;
    }

    /// Returns false when the event cannot have changed what is on screen.
    fn handle(self: *App, ev: @import("platform/event.zig").Event) bool {
        // `receive` comes after the events.
        if (ev == .wake) return false;
        const handled = self.workbench.handle(ev);
        self.fulfil(handled.request);
        return handled.used;
    }

    /// Does what the editor asked for. An answer can lead to a new request.
    fn fulfil(self: *App, first: ?Request) void {
        var next = first;
        while (next) |request| next = switch (request) {
            .quit => {
                self.quit = true;
                return;
            },
            .copy => |text| blk: {
                clipboard.set(text);
                break :blk null;
            },
            .paste => blk: {
                const text = clipboard.get(self.editor.allocator) orelse break :blk null;
                defer self.editor.allocator.free(text);
                self.workbench.paste(text);
                break :blk null;
            },
            .pick => |pick| blk: {
                dialog.show(pick, &self.window);
                break :blk null;
            },
            .prompt => unreachable, // opened by the workbench
            .ask => |question| blk: {
                const answer = dialog.ask(&self.window, question.question, question.name);
                // The question can have been open for long.
                self.shared.now_ms = input.now();
                if (answer == null) self.editor.notify("Could not show a message box", .{});
                break :blk self.workbench.answer(question.question, answer orelse .cancel);
            },
        };
    }
};

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var window = try Window.init(.{});
    defer window.deinit();
    const assets = @import("assets");
    // Desktops show icons at most 256 pixels wide; a smaller one costs less.
    const full = try png.decode(init.gpa, assets.icon);
    const icon = full.shrink(init.gpa, 256, 256);
    full.deinit(init.gpa);
    if (icon) |small| {
        window.setIcon(small);
        small.deinit(init.gpa);
    } else |_| {}
    var renderer = try Renderer.init(&window, assets.logos);
    defer renderer.deinit();

    var app: App = .{
        .window = window,
        .renderer = renderer,
        .shared = .init(init.gpa, init.io),
        .editor = undefined,
        .workbench = undefined,
        .mailbox = .{ .allocator = init.gpa, .io = init.io, .wake = input.wake },
    };
    defer app.mailbox.deinit();
    defer app.shared.deinit();
    app.editor = try .init(&app.shared);
    defer app.editor.deinit();
    app.workbench.init(&app.editor);
    defer app.workbench.deinit();
    dialog.init(&app.mailbox);
    app.editor.mailbox = &app.mailbox;
    app.shared.environ = init.environ_map;

    // A high-DPI screen starts at a matching zoom.
    app.shared.screen_zoom = @intFromFloat(std.math.clamp(@round(app.window.displayScale()), Shared.min_zoom, Shared.max_zoom));
    const config_dir = fs.configDir(init.gpa, init.environ_map);
    defer if (config_dir) |dir| init.gpa.free(dir);
    app.shared.loader.dir = config_dir;
    app.editor.reloadConfig();
    app.editor.restore(args.len <= 1);
    if (args.len > 1) {
        if (fs.isDir(init.io, args[1])) app.editor.openFolder(args[1]) else app.editor.open(args[1]);
    }

    // Sleep until an event comes, handle all waiting events, then draw one
    // frame only if something changed. Nothing runs while the user does
    // nothing; a pending git diff or a check of the disk only sets a timeout.
    var dirty = true;
    while (!app.quit) {
        app.shared.now_ms = input.now();
        if (app.editor.tick()) dirty = true;
        if (dirty) app.draw();

        var next = input.wait(app.editor.timeLeft());
        app.shared.now_ms = input.now();
        dirty = false;
        while (next) |ev| : (next = input.poll()) {
            if (app.handle(ev)) dirty = true;
            if (app.quit) break;
        }
        if (app.receive()) dirty = true;
    }
}
