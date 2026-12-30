//! One running terminal: the output of its shell goes through the VT parser
//! to the grid, and keys, text and size go back to the shell. The shell is
//! behind `Port`, so this stays SDL-free and is tested with a fake one.
const std = @import("std");
const vt = @import("vt.zig");
const Grid = @import("grid.zig").Grid;
const keys = @import("keys.zig");
const event = @import("../platform/event.zig");
const KeyPress = event.KeyPress;

/// Where keys and the size go: the pty, or a test double.
pub const Port = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        write: *const fn (*anyopaque, []const u8) void,
        resize: *const fn (*anyopaque, u16, u16) void,
    };

    /// A port for `T`, which has `write` and `resize` methods.
    pub fn of(comptime T: type, target: *T) Port {
        const gen = struct {
            fn write(ptr: *anyopaque, bytes: []const u8) void {
                cast(ptr).write(bytes);
            }
            fn resize(ptr: *anyopaque, cols: u16, rows: u16) void {
                cast(ptr).resize(cols, rows);
            }
            fn cast(ptr: *anyopaque) *T {
                return @ptrCast(@alignCast(ptr));
            }
            const table: VTable = .{ .write = @This().write, .resize = @This().resize };
        };
        return .{ .ptr = target, .vtable = &gen.table };
    }

    pub fn write(self: Port, bytes: []const u8) void {
        self.vtable.write(self.ptr, bytes);
    }

    pub fn resize(self: Port, cols: u16, rows: u16) void {
        self.vtable.resize(self.ptr, cols, rows);
    }
};

pub const Session = struct {
    grid: Grid,
    parser: vt.Parser = .{},
    port: Port,
    modes: Modes = .{},
    /// The last character printed, for REP.
    last: u21 = ' ',
    /// The shell is gone.
    ended: bool = false,
    /// The OSC string being read.
    osc: std.ArrayList(u8) = .empty,
    /// What the last output asked to put on the clipboard.
    copied: ?[:0]u8 = null,

    /// Longer strings are dropped.
    const max_osc = 1 << 20;

    /// What the program asked for.
    const Modes = struct {
        /// DECCKM: arrows send `ESC O`.
        app_cursor: bool = false,
        bracketed_paste: bool = false,
        /// Mouse reports (modes 1000, 1002, 1003). Each has those before it
        /// too; a drag is a move with a button held.
        mouse: enum { none, clicks, drags, moves } = .none,
        /// Mouse reports as `CSI < ... M` (mode 1006), else the X10 bytes.
        sgr_mouse: bool = false,
    };

    pub fn init(allocator: std.mem.Allocator, port: Port, cols: u16, rows: u16, scrollback: usize) !Session {
        return .{ .grid = try .init(allocator, cols, rows, scrollback), .port = port };
    }

    pub fn deinit(self: *Session) void {
        self.forgetCopied();
        self.osc.deinit(self.grid.allocator);
        self.grid.deinit();
    }

    fn forgetCopied(self: *Session) void {
        if (self.copied) |text| self.grid.allocator.free(text);
        self.copied = null;
    }

    /// OSC 52 copies: `52`, where to (`c` or nothing for the clipboard) and
    /// the text in base64. A `?` asks for the clipboard and gets no answer.
    /// ESC is refused: in a paste, it could make the shell run the rest.
    fn copy(self: *Session, osc: []const u8) !void {
        var parts = std.mem.splitScalar(u8, osc, ';');
        if (!std.mem.eql(u8, parts.first(), "52")) return;
        const to = parts.next() orelse return;
        if (to.len > 0 and std.mem.indexOfScalar(u8, to, 'c') == null) return;
        const encoded = std.mem.trimEnd(u8, parts.rest(), "=");
        if (encoded.len == 0) return;
        const decoder = std.base64.standard_no_pad.Decoder;
        const allocator = self.grid.allocator;
        const text = try allocator.allocSentinel(u8, try decoder.calcSizeForSlice(encoded), 0);
        errdefer allocator.free(text);
        try decoder.decode(text, encoded);
        if (!std.unicode.utf8ValidateSlice(text) or std.mem.indexOfAny(u8, text, "\x00\x1b") != null) return error.NotText;
        self.forgetCopied();
        self.copied = text;
    }

    /// What the shell wrote.
    pub fn output(self: *Session, bytes: []const u8) void {
        self.forgetCopied();
        self.parser.feed(bytes, Handler{ .session = self });
    }

    /// The shell exited.
    pub fn end(self: *Session) void {
        self.ended = true;
        self.modes = .{};
        self.output("\x1b[0m\r\n[Process ended. Enter closes it.]");
        self.grid.cursor_visible = false;
    }

    /// Sends a key that is not typed text. False when it types text (or is
    /// not a terminal key), so the text that comes with it is sent instead.
    pub fn key(self: *Session, press: KeyPress) bool {
        var buffer: [16]u8 = undefined;
        self.port.write(keys.encode(press, self.modes.app_cursor, &buffer) orelse return false);
        return true;
    }

    /// The program asks for the mouse. If not, a drag selects and the wheel
    /// scrolls back.
    pub fn takesMouse(self: *const Session) bool {
        return self.modes.mouse != .none;
    }

    /// Sends `rows` wheel steps at a zero-based cell, positive away from
    /// the user.
    pub fn wheel(self: *Session, rows: isize, cell: [2]usize) void {
        for (0..@abs(rows)) |_| self.report(if (rows > 0) 64 else 65, false, cell);
    }

    /// Sends what the mouse did at a zero-based cell, if the program asks
    /// for that much. `button` is null for a move with none held.
    pub fn mouse(self: *Session, action: enum { press, release, move }, button: ?event.MouseButton, mods: event.Mods, cell: [2]usize) void {
        const asked = self.modes.mouse;
        const wanted = if (action != .move) asked != .none else if (button != null) asked == .drags or asked == .moves else asked == .moves;
        if (!wanted) return;
        var code: usize = if (button) |held| @backingInt(held) else 3;
        if (mods.shift) code += 4;
        if (mods.alt) code += 8;
        if (mods.ctrl) code += 16;
        if (action == .move) code += 32;
        self.report(code, action == .release, cell);
    }

    /// X10 reports do not say which button was let go.
    fn report(self: *Session, code: usize, release: bool, cell: [2]usize) void {
        const col, const row = cell;
        if (self.modes.sgr_mouse) {
            self.reply("\x1b[<{d};{d};{d}{c}", .{ code, col + 1, row + 1, @as(u8, if (release) 'm' else 'M') });
        } else {
            self.reply("\x1b[M{c}{c}{c}", .{ x10(if (release) code | 3 else code), x10(col + 1), x10(row + 1) });
        }
    }

    /// A number as one byte of an X10 report, which stops at 223.
    fn x10(number: usize) u8 {
        return @intCast(32 + @min(number, 223));
    }

    pub fn typeText(self: *Session, text: []const u8) void {
        self.port.write(text);
    }

    /// Pasted lines end with Enter, as if typed. Programs that ask for it
    /// get the paste marked, so they do not run it line by line.
    pub fn paste(self: *Session, text: []const u8) void {
        if (self.modes.bracketed_paste) self.port.write("\x1b[200~");
        var lines = std.mem.splitScalar(u8, text, '\n');
        var first = true;
        while (lines.next()) |line| : (first = false) {
            if (!first) self.port.write("\r");
            self.port.write(std.mem.trimEnd(u8, line, "\r"));
        }
        if (self.modes.bracketed_paste) self.port.write("\x1b[201~");
    }

    pub fn resize(self: *Session, cols: u16, rows: u16) void {
        if (cols == self.grid.cols and rows == self.grid.rows) return;
        self.grid.resize(cols, rows) catch return;
        self.port.resize(cols, rows);
    }

    fn reply(self: *Session, comptime format: []const u8, args: anytype) void {
        var buffer: [32]u8 = undefined;
        self.port.write(std.fmt.bufPrint(&buffer, format, args) catch return);
    }
};

/// What the parser calls: maps each action to the grid.
const Handler = struct {
    session: *Session,

    pub fn print(self: Handler, char: u21) void {
        self.session.last = char;
        self.session.grid.print(char);
    }

    pub fn control(self: Handler, byte: u8) void {
        const grid = &self.session.grid;
        switch (byte) {
            '\x08' => grid.backspace(),
            '\t' => grid.tab(),
            '\n', 0x0b, 0x0c => grid.lineFeed(),
            '\r' => grid.carriageReturn(),
            else => {},
        }
    }

    pub fn osc(self: Handler, part: vt.Osc) void {
        const session = self.session;
        const text = &session.osc;
        switch (part) {
            .start => text.clearRetainingCapacity(),
            // One byte too many tells that it is too long.
            .byte => |byte| if (text.items.len <= Session.max_osc) text.append(session.grid.allocator, byte) catch {},
            .end => if (text.items.len <= Session.max_osc) session.copy(text.items) catch {},
        }
    }

    pub fn esc(self: Handler, seq: vt.Esc) void {
        const grid = &self.session.grid;
        if (seq.intermediate == '(') {
            grid.graphics = seq.final == '0';
            return;
        }
        if (seq.intermediate != 0) return;
        switch (seq.final) {
            '7' => grid.saveCursor(),
            '8' => grid.restoreCursor(),
            'D' => grid.lineFeed(),
            'E' => {
                grid.carriageReturn();
                grid.lineFeed();
            },
            'M' => grid.reverseIndex(),
            'c' => {
                grid.reset();
                self.session.modes = .{};
            },
            else => {},
        }
    }

    pub fn csi(self: Handler, seq: *const vt.Csi) void {
        const session = self.session;
        const grid = &session.grid;
        if (seq.intermediate != 0) return;
        if (seq.private == '?') return self.mode(seq);
        if (seq.private == '>') {
            if (seq.final == 'c') session.reply("\x1b[>0;0;0c", .{});
            return;
        }
        if (seq.private != 0) return;
        const n = seq.param(0, 1);
        const x: i32 = grid.cursor.x;
        const y: i32 = grid.cursor.y;
        switch (seq.final) {
            '@' => grid.insertChars(n),
            'A' => grid.moveBy(0, -@as(i32, n)),
            'B', 'e' => grid.moveBy(0, n),
            'C', 'a' => grid.moveBy(n, 0),
            'D' => grid.moveBy(-@as(i32, n), 0),
            'E' => grid.moveTo(0, y + n),
            'F' => grid.moveTo(0, y - n),
            'G', '`' => grid.moveTo(@as(i32, n) - 1, y),
            'H', 'f' => grid.moveTo(@as(i32, seq.param(1, 1)) - 1, @as(i32, n) - 1),
            'd' => grid.moveTo(x, @as(i32, n) - 1),
            'J' => switch (seq.param(0, 0)) {
                0 => grid.eraseScreen(.to_end),
                1 => grid.eraseScreen(.to_start),
                2 => grid.eraseScreen(.all),
                3 => grid.clearScrollback(),
                else => {},
            },
            'K' => switch (seq.param(0, 0)) {
                0 => grid.eraseLine(.to_end),
                1 => grid.eraseLine(.to_start),
                2 => grid.eraseLine(.all),
                else => {},
            },
            'L' => grid.insertLines(n),
            'M' => grid.deleteLines(n),
            'P' => grid.deleteChars(n),
            'X' => grid.eraseChars(n),
            'S' => grid.scrollUp(n),
            'T' => grid.scrollDown(n),
            'Z' => grid.backTab(n),
            // REP: the last character again.
            'b' => for (0..n) |_| grid.print(session.last),
            'm' => grid.setStyle(seq.list()),
            'r' => grid.setRegion(seq.param(0, 0), seq.param(1, 0)),
            's' => grid.saveCursor(),
            'u' => grid.restoreCursor(),
            // Device status: OK, and where the cursor is.
            'n' => switch (seq.param(0, 0)) {
                5 => session.reply("\x1b[0n", .{}),
                6 => session.reply("\x1b[{d};{d}R", .{ y + 1, x + 1 }),
                else => {},
            },
            // Device attributes: a VT100 with advanced video.
            'c' => if (seq.param(0, 0) == 0) session.reply("\x1b[?1;2c", .{}),
            else => {},
        }
    }

    /// DEC private modes: `CSI ? n h` sets them, `l` resets them.
    fn mode(self: Handler, seq: *const vt.Csi) void {
        const session = self.session;
        const grid = &session.grid;
        const on = switch (seq.final) {
            'h' => true,
            'l' => false,
            else => return,
        };
        for (seq.list()) |number| switch (number) {
            1 => session.modes.app_cursor = on,
            7 => grid.autowrap = on,
            25 => grid.cursor_visible = on,
            47, 1047 => grid.setAlternate(on),
            1049 => if (on) {
                grid.saveCursor();
                grid.setAlternate(true);
            } else {
                grid.setAlternate(false);
                grid.restoreCursor();
            },
            1000 => session.modes.mouse = if (on) .clicks else .none,
            1002 => session.modes.mouse = if (on) .drags else .none,
            1003 => session.modes.mouse = if (on) .moves else .none,
            1006 => session.modes.sgr_mouse = on,
            2004 => session.modes.bracketed_paste = on,
            else => {},
        };
    }
};

const testing = std.testing;

/// Keeps what the session sends to the shell.
const FakePort = struct {
    sent: std.ArrayList(u8) = .empty,
    size: [2]u16 = .{ 0, 0 },

    fn deinit(self: *FakePort) void {
        self.sent.deinit(testing.allocator);
    }

    pub fn write(self: *FakePort, bytes: []const u8) void {
        self.sent.appendSlice(testing.allocator, bytes) catch unreachable;
    }

    pub fn resize(self: *FakePort, cols: u16, rows: u16) void {
        self.size = .{ cols, rows };
    }
};

fn expectRow(session: *const Session, row: usize, expected: []const u8) !void {
    var buffer: [256]u8 = undefined;
    var len: usize = 0;
    const grid = &session.grid;
    for (grid.line(grid.scrollbackCount() + row)) |cell| len += std.unicode.utf8Encode(cell.char, buffer[len..]) catch unreachable;
    try testing.expectEqualStrings(expected, std.mem.trimEnd(u8, buffer[0..len], " "));
}

test "output with escape sequences draws on the grid" {
    var port: FakePort = .{};
    defer port.deinit();
    var session: Session = try .init(testing.allocator, .of(FakePort, &port), 10, 3, 100);
    defer session.deinit();

    session.output("$ ls\r\n\x1b[1;34mdir\x1b[0m  file\r\n$ ");
    try expectRow(&session, 0, "$ ls");
    try expectRow(&session, 1, "dir  file");
    try testing.expect(session.grid.line(1)[0].style.bold);
    try testing.expectEqual(@import("grid.zig").Color.index(4), session.grid.line(1)[0].style.fg);
    // Move home, erase the screen, write at row 2 column 3.
    session.output("\x1b[H\x1b[2J\x1b[2;3Hx\x1b[K");
    try expectRow(&session, 0, "");
    try expectRow(&session, 1, "  x");
}

test "a repeated character and tabs back, as xterm's terminfo entry has them" {
    var port: FakePort = .{};
    defer port.deinit();
    var session: Session = try .init(testing.allocator, .of(FakePort, &port), 20, 3, 100);
    defer session.deinit();
    session.output("\x1b(0lq\x1b[4bk\x1b(B\r\n");
    try expectRow(&session, 0, "┌─────┐");
    session.output("0123456789\x1b[Zx\x1b[2Zy");
    try expectRow(&session, 1, "y1234567x9");
}

test "programs get answers to status and attribute queries" {
    var port: FakePort = .{};
    defer port.deinit();
    var session: Session = try .init(testing.allocator, .of(FakePort, &port), 10, 3, 100);
    defer session.deinit();
    session.output("ab\x1b[6n\x1b[c\x1b[5n");
    try testing.expectEqualStrings("\x1b[1;3R\x1b[?1;2c\x1b[0n", port.sent.items);
}

test "the alternate screen, cursor keys mode and bracketed paste" {
    var port: FakePort = .{};
    defer port.deinit();
    var session: Session = try .init(testing.allocator, .of(FakePort, &port), 10, 3, 100);
    defer session.deinit();
    session.output("shell\x1b[?1049h\x1b[?1h\x1b[?2004h\x1b[Hvim");
    try testing.expect(session.grid.alternate);
    try expectRow(&session, 0, "vim");

    try testing.expect(session.key(.{ .key = .up }));
    try testing.expect(!session.key(.{ .key = .char('a') }));
    session.paste("one\r\ntwo");
    try testing.expectEqualStrings("\x1bOA\x1b[200~one\rtwo\x1b[201~", port.sent.items);

    session.output("\x1b[?1049l\x1b[?1l");
    try expectRow(&session, 0, "shell");
    try testing.expectEqual(@as(u16, 5), session.grid.cursor.x);
    port.sent.clearRetainingCapacity();
    _ = session.key(.{ .key = .up });
    try testing.expectEqualStrings("\x1b[A", port.sent.items);
}

test "the wheel goes to a program that asks for the mouse" {
    var port: FakePort = .{};
    defer port.deinit();
    var session: Session = try .init(testing.allocator, .of(FakePort, &port), 10, 3, 100);
    defer session.deinit();
    try testing.expect(!session.takesMouse());

    session.output("\x1b[?1000h");
    try testing.expect(session.takesMouse());
    session.wheel(1, .{ 2, 1 });
    try testing.expectEqualStrings("\x1b[M`#\"", port.sent.items);
    port.sent.clearRetainingCapacity();
    session.output("\x1b[?1002h\x1b[?1006h");
    session.wheel(-2, .{ 4, 0 });
    try testing.expectEqualStrings("\x1b[<65;5;1M\x1b[<65;5;1M", port.sent.items);

    session.output("\x1b[?1000l");
    try testing.expect(!session.takesMouse());
}

test "clicks, drags and moves go to a program as far as it asks for them" {
    var port: FakePort = .{};
    defer port.deinit();
    var session: Session = try .init(testing.allocator, .of(FakePort, &port), 10, 3, 100);
    defer session.deinit();
    const Case = struct { modes: []const u8, sent: []const u8 };
    for ([_]Case{
        .{ .modes = "", .sent = "" },
        .{ .modes = "\x1b[?1006h", .sent = "" },
        .{ .modes = "\x1b[?1000h", .sent = "\x1b[<0;3;2M\x1b[<0;4;2m" },
        .{ .modes = "\x1b[?1002h", .sent = "\x1b[<0;3;2M\x1b[<32;4;2M\x1b[<0;4;2m" },
        // Like Claude Code: the last one counts.
        .{ .modes = "\x1b[?1000h\x1b[?1002h\x1b[?1003h", .sent = "\x1b[<0;3;2M\x1b[<32;4;2M\x1b[<0;4;2m\x1b[<35;5;2M" },
        // Without mode 1006, bytes from 32 on; 3 is any button let go.
        .{ .modes = "\x1b[?1003h\x1b[?1006l", .sent = "\x1b[M #\"\x1b[M@$\"\x1b[M#$\"\x1b[MC%\"" },
        .{ .modes = "\x1b[?1003l", .sent = "" },
    }) |case| {
        session.output(case.modes);
        port.sent.clearRetainingCapacity();
        session.mouse(.press, .left, .{}, .{ 2, 1 });
        session.mouse(.move, .left, .{}, .{ 3, 1 });
        session.mouse(.release, .left, .{}, .{ 3, 1 });
        session.mouse(.move, null, .{}, .{ 4, 1 });
        try testing.expectEqualStrings(case.sent, port.sent.items);
    }

    session.output("\x1b[?1000h\x1b[?1006h");
    port.sent.clearRetainingCapacity();
    session.mouse(.press, .middle, .{ .alt = true }, .{ 0, 0 });
    session.mouse(.release, .right, .{ .ctrl = true }, .{ 0, 0 });
    try testing.expectEqualStrings("\x1b[<9;1;1M\x1b[<18;1;1m", port.sent.items);
    // The mouse is free again once the program is gone.
    session.end();
    try testing.expect(!session.takesMouse());
}

test "a program can copy text, but not read the clipboard" {
    var port: FakePort = .{};
    defer port.deinit();
    var session: Session = try .init(testing.allocator, .of(FakePort, &port), 10, 3, 100);
    defer session.deinit();
    const Case = struct { []const u8, ?[]const u8 };
    for ([_]Case{
        .{ "\x1b]52;c;aMOxIQ==\x07", "h\u{F1}!" },
        // Without the padding, to no place in particular, ended by ST.
        .{ "\x1b]52;;aMOxIQ\x1b\\", "h\u{F1}!" },
        .{ "\x1b]52;c;b25l\x07\x1b]52;c;dHdv\x07", "two" },
        .{ "\x1b]52;c;b25l\x07\x1b]52;c;?\x07", "one" },
        .{ "\x1b]52;c;?\x07", null },
        .{ "\x1b]52;c;\x07", null },
        .{ "\x1b]52;c;not base64\x07", null },
        .{ "\x1b]52;p;b25l\x07", null },
        .{ "\x1b]52\x07", null },
        .{ "\x1b]0;c;b25l\x07", null },
        // Cut short.
        .{ "\x1b]52;c;b25l\x18", null },
        .{ "\x1b]52;c;b25l\x1b[m", null },
        // ESC, a byte that is no UTF-8, and 0.
        .{ "\x1b]52;c;YRti\x07", null },
        .{ "\x1b]52;c;/w==\x07", null },
        .{ "\x1b]52;c;AA==\x07", null },
    }) |case| {
        // Also when each byte comes in a read of its own.
        session.output(case[0]);
        try testing.expectEqualDeep(case[1], @as(?[]const u8, session.copied));
        for (case[0][0 .. case[0].len - 1]) |byte| session.output(&.{byte});
        session.output(case[0][case[0].len - 1 ..]);
        const last = if (std.mem.endsWith(u8, case[0], "?\x07")) null else case[1];
        try testing.expectEqualDeep(last, @as(?[]const u8, session.copied));
    }
    // It is asked for once.
    session.output("\x1b]52;c;b25l\x07");
    session.output("$ ");
    try testing.expectEqual(@as(?[:0]u8, null), session.copied);
    try testing.expectEqualStrings("", port.sent.items);
    try expectRow(&session, 0, "$");
}

test "a copy too long is dropped, and the next one works" {
    var port: FakePort = .{};
    defer port.deinit();
    var session: Session = try .init(testing.allocator, .of(FakePort, &port), 10, 3, 100);
    defer session.deinit();
    var chunk: [4096]u8 = undefined;
    for (&chunk, 0..) |*byte, i| byte.* = "YWFh"[i % 4];
    for ([_]usize{ 200, 257 }) |chunks| {
        session.output("\x1b]52;c;");
        for (0..chunks) |_| session.output(&chunk);
        session.output("\x07");
        const len = if (session.copied) |text| text.len else 0;
        try testing.expectEqual(@as(usize, if (chunks == 200) 200 * 4096 / 4 * 3 else 0), len);
    }
    try testing.expect(session.osc.items.len <= Session.max_osc + 1);
    session.output("\x1b]52;c;b25l\x07");
    try testing.expectEqualStrings("one", session.copied.?);
}

test "resize goes to the shell; an ended shell says so" {
    var port: FakePort = .{};
    defer port.deinit();
    var session: Session = try .init(testing.allocator, .of(FakePort, &port), 10, 3, 100);
    defer session.deinit();
    session.resize(40, 12);
    try testing.expectEqual([2]u16{ 40, 12 }, port.size);
    try testing.expectEqual(@as(u16, 40), session.grid.cols);
    session.end();
    try testing.expect(session.ended);
    try expectRow(&session, 1, "[Process ended. Enter closes it.]");
}
