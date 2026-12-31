//! Wires the platform and the open projects together.
const std = @import("std");
const Window = @import("platform/window.zig").Window;
const Renderer = @import("platform/renderer.zig").Renderer;
const input = @import("platform/input.zig");
const clipboard = @import("platform/clipboard.zig");
const dialog = @import("platform/dialog.zig");
const fs = @import("platform/fs.zig");
const png = @import("platform/png.zig");
const Request = @import("editor/editor.zig").Request;
const Shared = @import("editor/shared.zig").Shared;
const Projects = @import("ui/projects.zig").Projects;

const App = struct {
    window: Window,
    renderer: Renderer,
    projects: Projects,
    quit: bool = false,

    const receive_ms = 10;

    fn draw(self: *App) void {
        const projects = &self.projects;
        var title: [128]u8 = undefined;
        self.window.setTitle(projects.current().editor.title(&title));
        self.window.setCursor(if (projects.current().workbench.edgeCursor()) |edge| switch (edge) {
            .sidebar => .resize_x,
            .bottom => .resize_y,
        } else null);
        const size = self.renderer.outputSize();
        self.renderer.setZoom(projects.shared.zoom);
        projects.width = size.w;
        projects.height = size.h;
        projects.density = self.window.pixelDensity();
        projects.draw(self.renderer.canvas());
        self.renderer.present();
    }

    /// Takes what background threads posted, for a moment at most: a
    /// terminal that never stops must not keep the window from drawing and
    /// reading keys. True when something on screen may have changed.
    fn receive(self: *App) bool {
        const end = input.now() + receive_ms;
        var used = false;
        while (self.projects.receive()) |handled| {
            self.fulfil(handled.request);
            if (handled.used) used = true;
            if (input.now() < end) continue;
            input.wake();
            break;
        }
        return used;
    }

    /// Returns false when the event cannot have changed what is on screen.
    fn handle(self: *App, ev: @import("platform/event.zig").Event) bool {
        // `receive` comes after the events.
        if (ev == .wake) return false;
        const handled = self.projects.handle(ev);
        self.fulfil(handled.request);
        return handled.used;
    }

    /// Does what the projects ask for. An answer can lead to a new request.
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
                const allocator = self.projects.shared.allocator;
                const text = clipboard.get(allocator) orelse break :blk null;
                defer allocator.free(text);
                self.projects.paste(text);
                break :blk null;
            },
            .pick => |pick| blk: {
                dialog.show(pick, self.projects.current().id, &self.window);
                break :blk null;
            },
            // Done by the workbench and by `Projects`.
            .prompt, .project => unreachable,
            .ask => |question| blk: {
                // The question waits for its answer: show what it is about.
                self.draw();
                const answer = dialog.ask(&self.window, question.question, question.name);
                // The question can have been open for long.
                self.projects.shared.now_ms = input.now();
                if (answer == null) self.projects.current().editor.notify("Could not show a message box", .{});
                break :blk self.projects.answer(question.question, answer orelse .cancel);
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
        .projects = undefined,
    };
    const projects = &app.projects;
    try projects.init(init.gpa, init.io, input.wake);
    defer projects.deinit();
    dialog.init(&projects.dialogs);
    projects.shared.environ = init.environ_map;

    // A high-DPI screen starts at a matching zoom.
    projects.shared.screen_zoom = @intFromFloat(std.math.clamp(@round(app.window.displayScale()), Shared.min_zoom, Shared.max_zoom));
    const config_dir = fs.configDir(init.gpa, init.environ_map);
    defer if (config_dir) |dir| init.gpa.free(dir);
    projects.shared.loader.dir = config_dir;
    projects.start(if (args.len > 1) args[1] else null);

    // Sleep until an event comes, handle all waiting events, then draw one
    // frame only if something changed. Nothing runs while the user does
    // nothing; a pending git diff or a check of the disk only sets a timeout.
    var dirty = true;
    while (!app.quit) {
        projects.shared.now_ms = input.now();
        if (projects.tick()) dirty = true;
        if (dirty) app.draw();

        var next = input.wait(projects.timeLeft());
        projects.shared.now_ms = input.now();
        dirty = false;
        while (next) |ev| : (next = input.poll()) {
            if (app.handle(ev)) dirty = true;
            if (app.quit) break;
        }
        if (!app.quit and app.receive()) dirty = true;
    }
}
