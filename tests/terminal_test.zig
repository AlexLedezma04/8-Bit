//! End to end: terminals in the bottom panel with a real shell behind them
//! (/bin/sh, or cmd.exe on Windows), driven by key, text and mouse events.
const std = @import("std");
const builtin = @import("builtin");
const app = @import("8-bit");
const Session = @import("session.zig").Session;

const testing = std.testing;
const Area = app.editor.editor.Area;
const Request = app.editor.editor.Request;
const windows = builtin.os.tag == .windows;

const nothing: ?Request = null;

/// A command that prints `first-second`, while the command line itself
/// does not show it, so the screen tells the two apart.
fn echo(comptime first: []const u8, comptime second: []const u8) []const u8 {
    return if (windows) "echo " ++ first ++ "^-" ++ second else "echo " ++ first ++ "''-" ++ second;
}

fn run(session: *Session, command: []const u8) void {
    session.typeKeys(command);
    _ = session.press("enter");
}

/// The drawn text that is exactly `text`.
fn textAt(session: *const Session, text: []const u8) app.ui.canvas.Recorder.Text {
    for (session.recorder.texts.items) |item| if (std.mem.eql(u8, item.text, text)) return item;
    std.debug.panic("not on screen: {s}", .{text});
}

test "Ctrl+` starts a shell in the folder; keys and text go to it" {
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    const editor = session.editor;
    // Made after the file tree was read, so only the shell shows it.
    try session.write("only-here.txt", "");

    _ = session.press("ctrl+`");
    try testing.expectEqual(Area.bottom, editor.focus);
    try testing.expect(session.shows("Terminal 1"));
    run(&session, echo("8bit", "ok"));
    try session.waitForTerminal("8bit-ok");
    run(&session, if (windows) "dir /b" else "ls");
    try session.waitForTerminal("only-here.txt");

    // Escape is the shell's; window keys still work.
    _ = session.press("escape");
    try testing.expectEqual(Area.bottom, editor.focus);
    _ = session.press("ctrl+`");
    try testing.expect(!editor.bottom.shown);
    try testing.expectEqual(Area.editor, editor.focus);
    // Typing in the editor does not reach the shell.
    editor.open(session.path("b.txt"));
    session.typeKeys("abc");
    try testing.expect(session.shows("abcbee"));
    _ = session.press("ctrl+`");
    try testing.expectEqual(@as(usize, 1), editor.terminals.list.items.len);
    try testing.expect(session.shows("8bit-ok"));
}

test "tabs: a second terminal, Ctrl+Tab switches, the close button stops one" {
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    const terminals = &session.editor.terminals;
    _ = session.press("ctrl+`");
    run(&session, echo("first", "one"));
    try session.waitForTerminal("first-one");

    _ = session.press("ctrl+shift+`");
    try testing.expectEqual(@as(usize, 2), terminals.list.items.len);
    try testing.expectEqual(@as(usize, 1), terminals.active);
    try testing.expect(session.shows("Terminal 2"));
    try testing.expect(!session.shows("first-one"));
    _ = session.press("ctrl+tab");
    try testing.expectEqual(@as(usize, 0), terminals.active);
    try testing.expect(session.shows("first-one"));

    // The close button is right after the title.
    const tab = textAt(&session, "Terminal 1");
    _ = session.click(tab.x + app.ui.layout.Metrics.init(1).labelWidth("Terminal 1") + 8, tab.y + 8);
    try testing.expectEqual(@as(usize, 1), terminals.list.items.len);
    try testing.expect(session.shows("Terminal 2"));
    try testing.expect(!session.shows("Terminal 1"));
}

test "drag selects and Ctrl+Shift+C copies; Ctrl+Shift+V pastes; the wheel scrolls back" {
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    session.editor.bottom.size = 30;
    _ = session.press("ctrl+`");
    run(&session, echo("8bit", "ok"));
    try session.waitForTerminal("8bit-ok");

    const output = textAt(&session, "8bit-ok");
    // Right to left: the left edge is next to the sidebar's resize grip.
    session.drag(output.x + 7 * 8 + 1, output.y + 8, output.x + 6, output.y + 8);
    const copied = session.press("ctrl+shift+c").?;
    try testing.expectEqualStrings("8bit-ok", copied.copy);

    try testing.expectEqual(Request.paste, session.press("ctrl+shift+v").?);
    session.projects.paste(comptime echo("was", "pasted") ++ "\n");
    try session.waitForTerminal("was-pasted");

    run(&session, if (windows) "for /L %i in (1,1,60) do @echo L%i." else "seq -f L%g. 1 60");
    try session.waitForTerminal("L60.");
    try testing.expect(!session.shows("L1."));
    const line = textAt(&session, "L60.");
    for (0..40) |_| _ = session.send(.{ .wheel = .{ .x = line.x, .y = line.y, .dx = 0, .dy = 1, .mods = .{} } });
    try testing.expect(session.shows("L1."));
    try testing.expect(!session.shows("L60."));
    // Typing goes back to the bottom.
    session.typeKeys("x");
    try testing.expect(session.shows("L60."));
}

test "a shell that exits says so, Enter closes it, Ctrl+` starts a new one" {
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    const editor = session.editor;
    _ = session.press("ctrl+`");
    run(&session, "exit");
    try session.waitForTerminal("[Process ended. Enter closes it.]");
    _ = session.press("enter");
    try testing.expectEqual(@as(usize, 0), editor.terminals.list.items.len);
    try testing.expect(!editor.bottom.shown);
    try testing.expectEqual(Area.editor, editor.focus);

    // The number of a closed terminal is free again.
    _ = session.press("ctrl+`");
    try testing.expect(session.shows("Terminal 1"));
    run(&session, echo("new", "shell"));
    try session.waitForTerminal("new-shell");
}

test "colors and the alternate screen of a real program" {
    // cmd.exe has no printf; the parser and grid tests cover this on Windows.
    if (windows) return error.SkipZigTest;
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    _ = session.press("ctrl+`");
    // The quotes keep the words of the command line apart from the output.
    run(&session, "printf '\\033[1;31mre''d\\033[0m \\033[38;2;1;2;3mrg''b\\033[0m\\n'");
    try session.waitForTerminal("rgb");
    const theme = &session.workbench.theme;
    try testing.expectEqual(theme.terminal.bright_red, textAt(&session, "red").color);
    try testing.expectEqual(app.ui.theme.Color.rgb(0x010203), textAt(&session, "rgb").color);

    run(&session, "printf '\\033[?1049h\\033[Hfull''screen'");
    try session.waitForTerminal("fullscreen");
    try testing.expect(session.editor.terminals.current().?.session.grid.alternate);
    try testing.expect(!session.shows("rgb"));
    run(&session, "printf '\\033[?1049l'");
    try session.waitForTerminal("rgb");
    try testing.expect(!session.shows("fullscreen"));
}

test "keypad digits and operators reach the shell, also right after Enter" {
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    _ = session.press("ctrl+`");
    // Enter is the shell's: the text of the next key must not be swallowed.
    // SDL sends keypad keys as the keys they type (hide_numpad).
    _ = session.press("enter");
    run(&session, echo("7/8*9", "1+2.5"));
    try session.waitForTerminal("7/8*9-1+2.5");
}

test "a key without a name (ñ) reaches the shell right after a key the shell takes" {
    if (windows) return error.SkipZigTest; // cmd.exe's code page is not UTF-8
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    _ = session.press("ctrl+`");
    session.typeKeys("echo nix");
    _ = session.press("backspace");
    _ = session.send(.{ .key = .{ .key = .other } });
    _ = session.send(.{ .text = "ñ" });
    run(&session, "o''-ok");
    try session.waitForTerminal("niño-ok");
}

test "text with no key press (ó from a dead key) reaches the shell after a key the shell takes" {
    if (windows) return error.SkipZigTest; // cmd.exe's code page is not UTF-8
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    _ = session.press("ctrl+`");
    session.typeKeys("echo camix");
    _ = session.press("backspace");
    _ = session.send(.key_up);
    _ = session.send(.{ .text = "ó" });
    run(&session, "n''-ok");
    try session.waitForTerminal("camión-ok");
}

test "a wide character is drawn without a space for its second cell" {
    if (windows) return error.SkipZigTest; // cmd.exe's code page is not UTF-8
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    _ = session.press("ctrl+`");
    session.typeKeys("echo ");
    // Text arrives whole characters at a time.
    _ = session.send(.{ .text = "\u{4E2D}\u{6587}" });
    run(&session, "''-ok");
    try session.waitForTerminal("\u{4E2D}\u{6587}-ok");
}

test "an emoji of several characters keeps the columns programs count, and copies whole" {
    if (windows) return error.SkipZigTest; // cmd.exe's code page is not UTF-8
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    session.editor.bottom.size = 30;
    _ = session.press("ctrl+`");
    // A man, a joiner and a woman: 4 columns, as wcwidth counts them.
    session.typeKeys("printf 'W");
    _ = session.send(.{ .text = "\u{1F468}\u{200D}\u{1F469}" });
    run(&session, "|en''d\\n'");
    const shown = "W\u{1F468}\u{200D}\u{1F469}  |end";
    try session.waitForTerminal(shown);
    const row = textAt(&session, shown);
    session.drag(row.x + 9 * 8 + 1, row.y + 8, row.x + 2, row.y + 8);
    try testing.expectEqualStrings("W\u{1F468}\u{200D}\u{1F469}|end", session.press("ctrl+shift+c").?.copy);
}

test "the wheel goes to a fullscreen program that asks for the mouse" {
    if (windows) return error.SkipZigTest;
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    _ = session.press("ctrl+`");
    // Like Claude Code: SGR mouse reports, then it reads what comes.
    run(&session, "printf '\\033[?1000h\\033[?1006hre''ady\\n'; head -n 1 | sed 's/^.\\[</whe''el-/'");
    try session.waitForTerminal("ready");
    const bottom = session.workbench.frame().bottom.?;
    _ = session.send(.{ .wheel = .{ .x = bottom.x + 8 * 4 + 2, .y = bottom.y + bottom.h - 4, .dx = 0, .dy = 1, .mods = .{} } });
    _ = session.press("enter");
    try session.waitForTerminal("wheel-64;5;");
    try testing.expectEqual(@as(usize, 0), session.workbench.terminal.offset);
}

/// Runs a program that asks for the mouse with `modes` and waits. What it
/// gets shows on screen, with `^[` for ESC. Returns its screen, 8 by 16
/// pixels a cell. Most of the first column is the sidebar's resize grip.
fn runMouse(session: *Session, comptime modes: []const u8) !app.ui.layout.Rect {
    _ = session.press("ctrl+`");
    run(session, "printf '\\033[2J\\033[H" ++ modes ++ "re''ady\\n'; cat >/dev/null");
    try session.waitForTerminal("ready");
    return session.workbench.frame().bottom.?.splitTop(24)[1];
}

const sgr = "\\033[?1006h";

fn moveTo(session: *Session, x: f32, y: f32, left_down: bool) void {
    _ = session.send(.{ .mouse_move = .{ .x = x, .y = y, .left_down = left_down } });
}

test "clicks go to a program that asks for the mouse, at the cell under them" {
    if (windows) return error.SkipZigTest;
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    const screen = try runMouse(&session, "\\033[?1000h" ++ sgr);

    _ = session.click(screen.x + 8 * 4 + 2, screen.y + 16 * 2 + 2);
    try session.waitForTerminal("^[[<0;5;3M^[[<0;5;3m");
    _ = session.rightClick(screen.x + 9, screen.y + 1);
    try session.waitForTerminal("^[[<2;2;1M^[[<2;2;1m");
    // A click from elsewhere gives focus and is a click too.
    _ = session.press("ctrl+shift+e");
    _ = session.click(screen.x + 8 * 9, screen.y + 1);
    try testing.expectEqual(Area.bottom, session.editor.focus);
    try session.waitForTerminal("^[[<0;10;1M^[[<0;10;1m");

    // It asked for clicks only. The tabs and the rest of the window are not
    // its screen: the + opens a terminal and the x closes it.
    _ = session.press("enter");
    session.drag(screen.x + 8 * 20, screen.y + 1, screen.x + 8 * 30, screen.y + 1);
    try session.waitForTerminal("^[[<0;21;1M^[[<0;31;1m");
    const tab = textAt(&session, "Terminal 1");
    _ = session.click(tab.x + 2, tab.y + 4);
    _ = session.click(screen.x + 8 * 62, tab.y + 4);
    _ = session.press("ctrl+shift+`");
    try testing.expectEqual(@as(usize, 2), session.editor.terminals.list.items.len);
    _ = session.click(session.last("\u{D7}").?.x + 1, tab.y + 4);
    try testing.expectEqual(@as(usize, 1), session.editor.terminals.list.items.len);
    _ = session.click(screen.x + 8 * 3, screen.y + 16 * 5);
    try session.waitForTerminal("^[[<0;4;6M^[[<0;4;6m");
    try testing.expect(!session.shows("<0;63;") and !session.shows("<32;"));
}

test "drags and moves go to a program that asks for them; Shift and a drag selects" {
    if (windows) return error.SkipZigTest;
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    const screen = try runMouse(&session, "\\033[?1003h" ++ sgr);
    const ready = textAt(&session, "ready");

    // Moves inside one cell, over the tabs and outside the panel are not sent.
    moveTo(&session, screen.x + 8 * 6, screen.y + 1, false);
    moveTo(&session, screen.x + 8 * 6 + 5, screen.y + 9, false);
    moveTo(&session, screen.x + 8 * 7, screen.y - 5, false);
    moveTo(&session, screen.x + 8 * 7, screen.y - 100, false);
    moveTo(&session, -1, -1, false);
    moveTo(&session, screen.x + 8 * 8, screen.y + 1, false);
    try session.waitForTerminal("<35;9;1M");
    _ = textAt(&session, "^[[<35;7;1M^[[<35;9;1M");
    // A drag goes on outside the panel, at the nearest cell.
    session.drag(screen.x + 8 * 2, screen.y + 1, screen.x + 8 * 3, 0);
    try session.waitForTerminal("^[[<0;3;1M^[[<32;4;1M^[[<0;4;1m");
    try testing.expectEqual(nothing, session.press("ctrl+shift+c"));

    // With Shift the mouse is the terminal's, and the program hears nothing.
    const shift: app.platform.event.Mods = .{ .shift = true };
    _ = session.send(.{ .mouse_down = .{ .x = ready.x + 8 * 5 + 1, .y = ready.y + 4, .button = .left, .clicks = 1, .mods = shift } });
    moveTo(&session, ready.x + 1, ready.y + 4, true);
    _ = session.send(.mouse_up);
    try testing.expectEqualStrings("ready", session.press("ctrl+shift+c").?.copy);
    try testing.expect(!session.shows("<4;") and !session.shows("<32;6;"));
    // A click for the program ends the selection.
    _ = session.click(screen.x + 9, screen.y + 16 * 3);
    try testing.expectEqual(nothing, session.press("ctrl+shift+c"));
}

test "a held button is let go when another project or button takes over" {
    if (windows) return error.SkipZigTest;
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    const screen = try runMouse(&session, "\\033[?1002h" ++ sgr);
    const down = struct {
        fn at(target: *Session, button: app.platform.event.MouseButton, x: f32, y: f32) void {
            _ = target.send(.{ .mouse_down = .{ .x = x, .y = y, .button = button, .clicks = 1, .mods = .{} } });
        }
    }.at;
    down(&session, .left, screen.x + 9, screen.y + 1);
    down(&session, .right, screen.x + 17, screen.y + 1);
    _ = session.send(.mouse_up);
    _ = session.send(.mouse_up);
    try session.waitForTerminal("^[[<0;2;1M^[[<0;2;1m^[[<2;3;1M^[[<2;3;1m");

    down(&session, .left, screen.x + 25, screen.y + 1);
    try session.open(session.path("a"));
    _ = session.send(.mouse_up);
    _ = session.press("alt+page_up");
    try session.waitForTerminal("^[[<0;4;1M^[[<0;4;1m");
}

test "scrolled back, the mouse is the terminal's even if the program asks for it" {
    if (windows) return error.SkipZigTest;
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    _ = session.press("ctrl+`");
    run(&session, "seq -f L%g. 1 60; cat >/dev/null");
    try session.waitForTerminal("L60.");
    const line = textAt(&session, "L60.");
    const wheel = struct {
        fn by(target: *Session, at: app.ui.canvas.Recorder.Text, dy: f32) void {
            _ = target.send(.{ .wheel = .{ .x = at.x + 9, .y = at.y, .dx = 0, .dy = dy, .mods = .{} } });
        }
    }.by;
    wheel(&session, line, 2);
    const terminal = &session.workbench.terminal;
    try testing.expectEqual(@as(usize, 6), terminal.offset);
    session.editor.terminals.current().?.session.output("\x1b[?1003h\x1b[?1006h");
    const above = textAt(&session, "L50.");
    session.drag(above.x + 4 * 8 + 1, above.y + 4, above.x + 1, above.y + 4);
    try testing.expectEqualStrings("L50.", session.press("ctrl+shift+c").?.copy);
    // The wheel gets back down, and from there on it is the program's.
    wheel(&session, line, -2);
    try testing.expectEqual(@as(usize, 0), terminal.offset);
    wheel(&session, line, -1);
    try session.waitForTerminal("^[[<65;2;");
    try testing.expect(!session.shows("[<0;") and !session.shows("[<64;"));
}

test "the mouse selects again once the program gives it back or is gone" {
    if (windows) return error.SkipZigTest;
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    const screen = try runMouse(&session, "\\033[?1000h" ++ sgr);
    _ = session.press("ctrl+c");
    run(&session, "printf '\\033[2J\\033[H\\033[?1000lfr''ee\\n'");
    try session.waitForTerminal("free");
    session.drag(screen.x + 8 * 4 + 1, screen.y + 4, screen.x + 1, screen.y + 4);
    try testing.expectEqualStrings("free", session.press("ctrl+shift+c").?.copy);

    // A shell that ends with the mouse still asked for: Enter closes it, and
    // the wheel scrolls back.
    run(&session, "seq 1 60; printf '\\033[?1000h'; exit");
    try session.waitForTerminal("[Process ended");
    _ = session.send(.{ .wheel = .{ .x = screen.x + 8, .y = screen.y + 8, .dx = 0, .dy = 2, .mods = .{} } });
    try testing.expect(session.workbench.terminal.offset > 0);
    _ = session.click(screen.x + 8, screen.y + 8);
}

test "a program copies text to the clipboard, also from a project that is not shown" {
    if (windows) return error.SkipZigTest;
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    const copied = struct {
        /// The next request that the output of a terminal makes.
        fn next(target: *Session) ![]const u8 {
            const clock: std.Io.Clock = .awake;
            const deadline = clock.now(testing.io).addDuration(.fromMilliseconds(10_000));
            while (clock.now(testing.io).nanoseconds < deadline.nanoseconds) {
                const handled = target.projects.receive() orelse {
                    std.Thread.yield() catch {};
                    continue;
                };
                if (handled.request) |request| return request.copy;
            }
            return error.Timeout;
        }
    }.next;
    _ = session.press("ctrl+`");
    run(&session, "printf '\\033]52;c;aMOxIQ==\\007'");
    try testing.expectEqualStrings("h\u{F1}!", try copied(&session));

    run(&session, "sleep 0.3; printf '\\033]52;c;b25l\\007'");
    try session.open(session.path("a"));
    const shown = session.editor;
    try testing.expectEqualStrings("one", try copied(&session));
    session.draw();
    try testing.expectEqual(shown, session.editor);
}

test "the terminal button in the status bar and Alt+T show and hide the terminal" {
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    const editor = session.editor;
    editor.open(session.path("b.txt"));
    session.draw();
    // An icon, not a word; its frame is drawn in the status bar text color.
    try testing.expect(!session.inStatusBar("Terminal"));
    const button = app.ui.status_bar.terminalButton(.init(1), session.workbench.frame().status);
    const icon_color = session.workbench.theme.status_bar_text;
    try testing.expect(session.recorder.filled(icon_color) >= 4);

    _ = session.click(button.x + button.w / 2, button.y + button.h / 2);
    try testing.expect(editor.bottom.shown);
    // The tabs of the terminals take one compact row.
    const bottom = session.workbench.frame().bottom.?;
    const tab = session.last("Terminal 1").?;
    try testing.expect(tab.y >= bottom.y and tab.y + 16 <= bottom.y + 24);
    try testing.expectEqual(@as(usize, 1), editor.terminals.list.items.len);
    // Hidden again even when the editor has focus.
    _ = session.click(500, 100);
    try testing.expectEqual(Area.editor, editor.focus);
    _ = session.click(button.x + button.w / 2, button.y + button.h / 2);
    try testing.expect(!editor.bottom.shown);

    _ = session.press("alt+t");
    try testing.expect(editor.bottom.shown);
    try testing.expectEqual(Area.bottom, editor.focus);
    // Alt+T works from inside the terminal too.
    _ = session.press("alt+t");
    try testing.expect(!editor.bottom.shown);
    try testing.expectEqual(@as(usize, 1), editor.terminals.list.items.len);
}

test "a repository made or deleted in the terminal shows up once its output rests" {
    if (windows) return error.SkipZigTest;
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    const editor = session.editor;

    _ = session.press("ctrl+`");
    run(&session, "rm -rf .git && touch made.txt && " ++ comptime echo("gone", "now"));
    try session.waitForTerminal("gone-now");
    // Not yet: the output must rest first.
    try testing.expect(editor.git.ready());
    editor.shared.now_ms += 1000;
    _ = session.waitForGit();
    try testing.expect(!editor.git.ready());
    try testing.expect(session.last("Git") == null);
    try testing.expect(session.shows("made.txt"));

    run(&session, "git init -q -b main && " ++ comptime echo("back", "again"));
    try session.waitForTerminal("back-again");
    editor.shared.now_ms += 1000;
    _ = session.waitForGit();
    try testing.expect(editor.git.ready());
    try testing.expect(session.last("Git") != null);
    try testing.expect(session.inStatusBar("main"));
}

test "the + button opens more terminals; numbers are reused, smallest first" {
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    const terminals = &session.editor.terminals;
    _ = session.press("alt+t");

    // The + comes right after the last tab.
    for (0..2) |_| {
        const bottom = session.workbench.frame().bottom.?;
        const last = session.last(terminals.list.items[terminals.list.items.len - 1].name()).?;
        const plus_x = last.x + app.ui.layout.Metrics.init(1).labelWidth("Terminal 1") + 3 * 8 + 12;
        try testing.expect(plus_x < bottom.x + bottom.w);
        _ = session.click(plus_x, bottom.y + 12);
    }
    try testing.expectEqual(@as(usize, 3), terminals.list.items.len);
    try testing.expectEqual(@as(usize, 2), terminals.active);
    try testing.expect(session.shows("Terminal 3"));

    // Close Terminal 2: the next one is Terminal 2 again, then 4.
    session.editor.closeTerminal(1);
    session.editor.openTerminal();
    try testing.expectEqualStrings("Terminal 2", terminals.list.items[2].name());
    session.editor.openTerminal();
    try testing.expectEqualStrings("Terminal 4", terminals.list.items[3].name());
    session.draw();
    for ([_][]const u8{ "Terminal 1", "Terminal 3", "Terminal 2", "Terminal 4" }) |name| try testing.expect(session.shows(name));
}

/// `stty size` says the rows and columns that fill the panel below its tabs.
fn expectShellFillsPanel(session: *Session) !void {
    const metrics: app.ui.layout.Metrics = .init(1);
    const bottom = session.workbench.frame().bottom.?;
    const rows = metrics.rows(bottom.h - app.ui.tabs.height(metrics, .compact));
    var buffer: [32]u8 = undefined;
    run(session, "echo size-$(stty size)");
    try session.waitForTerminal(try std.fmt.bufPrint(&buffer, "size-{d} {d}", .{ rows, metrics.cols(bottom.w) }));
}

test "the shell gets the size of the panel, and the new one after a resize" {
    if (windows) return error.SkipZigTest;
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    _ = session.press("ctrl+`");
    try expectShellFillsPanel(&session);
    session.editor.bottom.size = 25;
    session.draw();
    try expectShellFillsPanel(&session);
}

test "a smaller panel keeps the bottom lines; a bigger one brings the top ones back" {
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    _ = session.press("ctrl+`");
    run(&session, if (windows) "for /L %i in (1,1,30) do @echo L%i." else "seq -f L%g. 1 30");
    try session.waitForTerminal("L30.");
    try testing.expect(session.shows("L20."));

    session.editor.bottom.size = 8;
    session.draw();
    try testing.expect(session.shows("L30."));
    try testing.expect(!session.shows("L20."));
    session.editor.bottom.size = 14;
    session.draw();
    try testing.expect(session.shows("L20."));
    try testing.expect(session.shows("L30."));
}

test "wide characters take two cells and copy without the gap; combining marks take none" {
    if (windows) return error.SkipZigTest;
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    session.editor.bottom.size = 30;
    _ = session.press("ctrl+`");
    // 日, 本 and a combining acute accent, in octal.
    run(&session, "printf 'W\\346\\227\\245\\346\\234\\254e\\314\\201|end\\n'");
    try session.waitForTerminal("W日本e|end");
    const row = textAt(&session, "W日本e|end");
    session.drag(row.x + 10 * 8 + 1, row.y + 8, row.x + 6, row.y + 8);
    try testing.expectEqualStrings("W日本e|end", session.press("ctrl+shift+c").?.copy);
}

test "a program that never stops printing is slowed down, and its terminal still closes" {
    if (windows) return error.SkipZigTest;
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    _ = session.press("ctrl+`");
    run(&session, "yes");
    // Nothing takes the output, as when the window is busy.
    const shown = session.editor.terminals.current().?;
    const max = app.editor.terminals.Terminal.max_unread;
    const clock: std.Io.Clock = .awake;
    const deadline = clock.now(testing.io).addDuration(.fromMilliseconds(10_000));
    while (shown.unread.load(.monotonic) <= max) {
        if (clock.now(testing.io).nanoseconds > deadline.nanoseconds) return error.Timeout;
        std.Thread.yield() catch {};
    }
    try testing.io.sleep(.fromMilliseconds(100), .awake);
    try testing.expect(shown.unread.load(.monotonic) < max + (2 << 20));
    session.editor.closeTerminal(0);
    try testing.expectEqual(@as(usize, 0), session.editor.terminals.list.items.len);
}

test "output that was taken no longer counts" {
    var session: Session = undefined;
    try session.init();
    defer session.deinit();
    _ = session.press("ctrl+`");
    run(&session, if (windows) "for /L %i in (1,1,300) do @echo L%i." else "seq -f L%g. 1 300");
    try session.waitForTerminal("L300.");
    while (session.projects.receive()) |_| {}
    try testing.expect(session.editor.terminals.current().?.unread.load(.monotonic) < 4096);
}
