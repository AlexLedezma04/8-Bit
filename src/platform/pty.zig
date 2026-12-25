//! A shell in a pseudo-terminal: `/dev/ptmx` and fork on Linux and macOS,
//! ConPTY on Windows, behind one API picked at compile time. Output is read
//! on a thread of its own and handed to a callback. No SDL, so the tests run
//! a real shell.
const std = @import("std");
const builtin = @import("builtin");

pub const Options = struct {
    /// The shell program; empty means `$SHELL` (else /bin/sh) and, on
    /// Windows, PowerShell. Windows takes a whole command line.
    shell: []const u8 = "",
    /// Where the shell starts; null is the current folder.
    cwd: ?[]const u8 = null,
    /// The environment of the shell, with `TERM` added. Null: only `TERM`.
    /// Windows always passes on its own environment.
    env: ?*const std.process.Environ.Map = null,
    cols: u16 = 80,
    rows: u16 = 24,
    context: *anyopaque,
    /// Called on the reader thread with each piece of output, then once with
    /// null when the shell is gone. Not called after `destroy` starts.
    on_output: *const fn (context: *anyopaque, bytes: ?[]const u8) void,
};

pub const Pty = if (builtin.os.tag == .windows) WindowsPty else PosixPty;

const mac = builtin.os.tag == .macos;

const read_size = 64 * 1024;

const PosixPty = struct {
    const c = std.c;
    extern "c" fn grantpt(fd: c.fd_t) c_int;
    extern "c" fn unlockpt(fd: c.fd_t) c_int;
    extern "c" fn ptsname(fd: c.fd_t) ?[*:0]const u8;

    // std lacks the Mac's.
    const set_size: c_int = if (mac) @bitCast(@as(c_uint, 0x80087467)) else c.T.IOCSWINSZ;
    const set_terminal: c_int = if (mac) 0x20007461 else c.T.IOCSCTTY;

    allocator: std.mem.Allocator,
    master: c.fd_t,
    pid: c.pid_t,
    /// Writing to it stops the reader.
    stop: [2]c.fd_t,
    thread: std.Thread,
    context: *anyopaque,
    on_output: *const fn (*anyopaque, ?[]const u8) void,

    pub fn spawn(allocator: std.mem.Allocator, options: Options) !*PosixPty {
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const flags: c.O = .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true };
        const fd = try check(c.open("/dev/ptmx", flags));
        errdefer _ = c.close(fd);
        _ = try check(grantpt(fd));
        _ = try check(unlockpt(fd));
        // Open before the fork: a Mac reads the end of a pty nobody has open yet.
        const slave = try check(c.open(ptsname(fd) orelse return error.Unexpected, flags));
        defer _ = c.close(slave);
        const size: c.winsize = .{ .row = options.rows, .col = options.cols, .xpixel = 0, .ypixel = 0 };
        _ = c.ioctl(fd, set_size, &size);

        // Everything the child needs is made before the fork: after it, only
        // system calls are safe.
        const env = try environment(arena, options.env);
        const shell = if (options.shell.len > 0) options.shell else if (options.env) |map| map.get("SHELL") orelse "/bin/sh" else "/bin/sh";
        const programs = try candidates(arena, shell, if (options.env) |map| map.get("PATH") else null);
        const argv = try arena.allocSentinel(?[*:0]const u8, 1, null);
        // The dash asks for a login shell: apps on a Mac start without the user's PATH.
        argv[0] = if (mac) try std.fmt.allocPrintSentinel(arena, "-{s}", .{std.fs.path.basename(shell)}, 0) else programs[0];
        const cwd: ?[*:0]const u8 = if (options.cwd) |dir| try arena.dupeSentinel(u8, dir, 0) else null;

        var stop: [2]c.fd_t = undefined;
        _ = try check(c.pipe(&stop));
        errdefer for (stop) |end| {
            _ = c.close(end);
        };
        for (stop) |end| _ = c.fcntl(end, c.F.SETFD, @as(c_int, c.FD_CLOEXEC));

        const pid = try check(c.fork());
        if (pid == 0) child(slave, cwd, programs, argv, env);
        errdefer {
            _ = c.kill(pid, .KILL);
            reap(pid);
        }

        const self = try allocator.create(PosixPty);
        errdefer allocator.destroy(self);
        self.* = .{
            .allocator = allocator,
            .master = fd,
            .pid = pid,
            .stop = stop,
            .thread = undefined,
            .context = options.context,
            .on_output = options.on_output,
        };
        self.thread = try std.Thread.spawn(.{}, readLoop, .{self});
        return self;
    }

    /// The child side of the fork: a new session with the pty as its
    /// terminal, then the shell.
    fn child(slave: c.fd_t, cwd: ?[*:0]const u8, programs: []const [*:0]const u8, argv: [*:null]const ?[*:0]const u8, env: [*:null]const ?[*:0]const u8) noreturn {
        _ = c.setsid();
        _ = c.ioctl(slave, set_terminal, @as(c_int, 0));
        for (0..3) |std_fd| _ = c.dup2(slave, @intCast(std_fd));
        if (cwd) |dir| _ = c.chdir(dir);
        // Ignored signals stay ignored after exec: the editor ignores
        // SIGPIPE, and one started in the background ignores SIGINT. The
        // shell gets them all back.
        const default: c.Sigaction = .{ .handler = .{ .handler = c.SIG.DFL }, .mask = std.posix.sigemptyset(), .flags = 0 };
        for (1..32) |number| {
            const signal: c.SIG = @fromBackingInt(@as(u32, @intCast(number)));
            if (signal != .KILL and signal != .STOP) _ = c.sigaction(signal, &default, null);
        }
        const none = std.posix.sigemptyset();
        _ = c.sigprocmask(c.SIG.SETMASK, &none, null);
        for (programs) |program| _ = c.execve(program, argv, env);
        c._exit(127);
    }

    /// The paths to try for `shell`: itself if it has a slash, else each
    /// folder of PATH.
    fn candidates(arena: std.mem.Allocator, shell: []const u8, path: ?[]const u8) ![]const [*:0]const u8 {
        var list: std.ArrayList([*:0]const u8) = .empty;
        if (std.mem.indexOfScalar(u8, shell, '/') != null) {
            try list.append(arena, try arena.dupeSentinel(u8, shell, 0));
        } else {
            var dirs = std.mem.tokenizeScalar(u8, path orelse "/usr/local/bin:/usr/bin:/bin", ':');
            while (dirs.next()) |dir| try list.append(arena, try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ dir, shell }, 0));
        }
        if (list.items.len == 0) return error.FileNotFound;
        return list.items;
    }

    fn environment(arena: std.mem.Allocator, env: ?*const std.process.Environ.Map) ![*:null]const ?[*:0]const u8 {
        var map: std.process.Environ.Map = if (env) |given| try given.clone(arena) else .init(arena);
        try map.put("TERM", "xterm-256color");
        try map.put("COLORTERM", "truecolor");
        // Apps on a Mac start without it, and shells then take UTF-8 for bytes.
        if (mac and map.get("LANG") == null) try map.put("LANG", "en_US.UTF-8");
        const block = try map.createPosixBlock(arena, .{});
        return @ptrCast(block.slice.ptr);
    }

    fn readLoop(self: *PosixPty) void {
        var buffer: [read_size]u8 = undefined;
        while (true) {
            var fds = [_]c.pollfd{
                .{ .fd = self.master, .events = c.POLL.IN, .revents = 0 },
                .{ .fd = self.stop[0], .events = c.POLL.IN, .revents = 0 },
            };
            const polled = c.poll(&fds, fds.len, -1);
            if (c.errno(polled) == .INTR) continue;
            if (c.errno(polled) != .SUCCESS or fds[1].revents != 0) return;
            const got = c.read(self.master, &buffer, buffer.len);
            switch (c.errno(got)) {
                .SUCCESS => if (got == 0) break else self.on_output(self.context, buffer[0..@intCast(got)]),
                .INTR, .AGAIN => {},
                // EIO: every program on the terminal has closed it.
                else => break,
            }
        }
        self.on_output(self.context, null);
    }

    /// Writes all of `bytes` to the shell.
    pub fn write(self: *PosixPty, bytes: []const u8) void {
        var rest = bytes;
        while (rest.len > 0) {
            const wrote = c.write(self.master, rest.ptr, rest.len);
            switch (c.errno(wrote)) {
                .SUCCESS => rest = rest[@intCast(wrote)..],
                .INTR, .AGAIN => {},
                else => return,
            }
        }
    }

    /// Tells the shell its new size; it gets SIGWINCH.
    pub fn resize(self: *PosixPty, cols: u16, rows: u16) void {
        const size: c.winsize = .{ .row = rows, .col = cols, .xpixel = 0, .ypixel = 0 };
        _ = c.ioctl(self.master, set_size, &size);
    }

    /// Stops the reader, hangs up the shell and waits for it.
    pub fn destroy(self: *PosixPty) void {
        _ = c.write(self.stop[1], "x", 1);
        self.thread.join();
        _ = c.kill(self.pid, .HUP);
        _ = c.close(self.master);
        reap(self.pid);
        for (self.stop) |end| _ = c.close(end);
        self.allocator.destroy(self);
    }

    /// Waits a moment for `pid` to end, then kills it.
    fn reap(pid: c.pid_t) void {
        for (0..20) |_| {
            if (c.waitpid(pid, null, c.W.NOHANG) != 0) return;
            const pause: c.timespec = .{ .sec = 0, .nsec = 5 * std.time.ns_per_ms };
            _ = c.nanosleep(&pause, null);
        }
        _ = c.kill(pid, .KILL);
        _ = c.waitpid(pid, null, 0);
    }

    fn check(rc: c_int) !c_int {
        return switch (c.errno(rc)) {
            .SUCCESS => rc,
            .NOENT => error.FileNotFound,
            .ACCES, .PERM => error.AccessDenied,
            .NOMEM => error.OutOfMemory,
            else => error.Unexpected,
        };
    }
};

const WindowsPty = struct {
    const windows = std.os.windows;
    const HANDLE = windows.HANDLE;
    const DWORD = windows.DWORD;
    const BOOL = windows.BOOL;
    const HPCON = *anyopaque;
    const Coord = extern struct { x: i16, y: i16 };
    const StartupInfoEx = extern struct { info: windows.STARTUPINFOW, attributes: ?*anyopaque };
    const ProcessInfo = extern struct { process: HANDLE, thread: HANDLE, process_id: DWORD, thread_id: DWORD };

    const pseudoconsole_attribute = 0x00020016;
    const extended_startupinfo_present = 0x00080000;
    const startf_usestdhandles = 0x00000100;
    const infinite = 0xffffffff;

    extern "kernel32" fn CreatePipe(read: *HANDLE, write: *HANDLE, attributes: ?*anyopaque, size: DWORD) callconv(.winapi) BOOL;
    extern "kernel32" fn CreatePseudoConsole(size: Coord, input: HANDLE, output: HANDLE, flags: DWORD, console: *HPCON) callconv(.winapi) i32;
    extern "kernel32" fn ResizePseudoConsole(console: HPCON, size: Coord) callconv(.winapi) i32;
    extern "kernel32" fn ClosePseudoConsole(console: HPCON) callconv(.winapi) void;
    extern "kernel32" fn InitializeProcThreadAttributeList(list: ?*anyopaque, count: DWORD, flags: DWORD, size: *usize) callconv(.winapi) BOOL;
    extern "kernel32" fn UpdateProcThreadAttribute(list: *anyopaque, flags: DWORD, attribute: usize, value: ?*anyopaque, size: usize, previous: ?*anyopaque, returned: ?*usize) callconv(.winapi) BOOL;
    extern "kernel32" fn DeleteProcThreadAttributeList(list: *anyopaque) callconv(.winapi) void;
    extern "kernel32" fn CreateProcessW(name: ?[*:0]const u16, command: ?[*:0]u16, process_attributes: ?*anyopaque, thread_attributes: ?*anyopaque, inherit: BOOL, flags: DWORD, env: ?*anyopaque, cwd: ?[*:0]const u16, startup: *StartupInfoEx, info: *ProcessInfo) callconv(.winapi) BOOL;
    extern "kernel32" fn ReadFile(file: HANDLE, buffer: [*]u8, size: DWORD, read: *DWORD, overlapped: ?*anyopaque) callconv(.winapi) BOOL;
    extern "kernel32" fn WriteFile(file: HANDLE, buffer: [*]const u8, size: DWORD, written: *DWORD, overlapped: ?*anyopaque) callconv(.winapi) BOOL;
    extern "kernel32" fn WaitForSingleObject(handle: HANDLE, ms: DWORD) callconv(.winapi) DWORD;
    extern "kernel32" fn TerminateProcess(process: HANDLE, code: c_uint) callconv(.winapi) BOOL;
    extern "kernel32" fn CloseHandle(handle: HANDLE) callconv(.winapi) BOOL;

    allocator: std.mem.Allocator,
    console: HPCON = undefined,
    /// Closed once, by whoever comes first: the waiter when the shell ends,
    /// or `destroy`.
    console_closed: std.atomic.Value(bool) = .init(false),
    input: HANDLE = undefined,
    output: HANDLE = undefined,
    process: HANDLE = undefined,
    /// The process thread attribute list, which must be pointer aligned.
    attributes: []align(@alignOf(usize)) u8 = &.{},
    reader: std.Thread = undefined,
    waiter: std.Thread = undefined,
    stopping: std.atomic.Value(bool) = .init(false),
    context: *anyopaque,
    on_output: *const fn (*anyopaque, ?[]const u8) void,

    pub fn spawn(allocator: std.mem.Allocator, options: Options) !*WindowsPty {
        var arena_state: std.heap.ArenaAllocator = .init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const self = try allocator.create(WindowsPty);
        errdefer allocator.destroy(self);
        self.* = .{ .allocator = allocator, .context = options.context, .on_output = options.on_output };

        var in_read: HANDLE = undefined;
        var in_write: HANDLE = undefined;
        var out_read: HANDLE = undefined;
        var out_write: HANDLE = undefined;
        if (!CreatePipe(&in_read, &in_write, null, 0).toBool()) return error.Unexpected;
        errdefer _ = CloseHandle(in_write);
        defer _ = CloseHandle(in_read);
        if (!CreatePipe(&out_read, &out_write, null, 0).toBool()) return error.Unexpected;
        errdefer _ = CloseHandle(out_read);
        defer _ = CloseHandle(out_write);

        if (CreatePseudoConsole(coord(options.cols, options.rows), in_read, out_write, 0, &self.console) != 0) return error.Unexpected;
        errdefer self.closeConsole();

        var size: usize = 0;
        _ = InitializeProcThreadAttributeList(null, 1, 0, &size);
        const attributes = try allocator.alignedAlloc(u8, .of(usize), size);
        errdefer allocator.free(attributes);
        if (!InitializeProcThreadAttributeList(attributes.ptr, 1, 0, &size).toBool()) return error.Unexpected;
        errdefer DeleteProcThreadAttributeList(attributes.ptr);
        if (!UpdateProcThreadAttribute(attributes.ptr, 0, pseudoconsole_attribute, self.console, @sizeOf(HPCON), null, null).toBool()) return error.Unexpected;

        var startup: StartupInfoEx = .{ .info = std.mem.zeroes(windows.STARTUPINFOW), .attributes = attributes.ptr };
        startup.info.cb = @sizeOf(StartupInfoEx);
        // Without this, a shell started from a redirected parent writes to
        // the parent's handles instead of the console.
        startup.info.dwFlags = startf_usestdhandles;
        const command = try std.unicode.wtf8ToWtf16LeAllocZ(arena, if (options.shell.len > 0) options.shell else "powershell.exe");
        const cwd = if (options.cwd) |dir| try std.unicode.wtf8ToWtf16LeAllocZ(arena, dir) else null;
        var info: ProcessInfo = undefined;
        if (!CreateProcessW(null, command.ptr, null, null, .FALSE, extended_startupinfo_present, null, if (cwd) |dir| dir.ptr else null, &startup, &info).toBool()) return error.FileNotFound;
        _ = CloseHandle(info.thread);
        errdefer {
            _ = TerminateProcess(info.process, 1);
            _ = CloseHandle(info.process);
        }
        self.input = in_write;
        self.output = out_read;
        self.process = info.process;
        self.attributes = attributes;

        self.reader = try std.Thread.spawn(.{}, readLoop, .{self});
        errdefer {
            self.stopping.store(true, .release);
            self.closeConsole();
            self.reader.join();
        }
        self.waiter = try std.Thread.spawn(.{}, waitLoop, .{self});
        return self;
    }

    fn coord(cols: u16, rows: u16) Coord {
        return .{ .x = @intCast(@min(cols, std.math.maxInt(i16))), .y = @intCast(@min(rows, std.math.maxInt(i16))) };
    }

    fn readLoop(self: *WindowsPty) void {
        var buffer: [read_size]u8 = undefined;
        while (true) {
            var got: DWORD = 0;
            if (!ReadFile(self.output, &buffer, buffer.len, &got, null).toBool() or got == 0) break;
            if (self.stopping.load(.acquire)) return;
            self.on_output(self.context, buffer[0..got]);
        }
        if (!self.stopping.load(.acquire)) self.on_output(self.context, null);
    }

    /// ConPTY keeps its pipe open after the shell ends; closing the console
    /// then ends the reader.
    fn waitLoop(self: *WindowsPty) void {
        _ = WaitForSingleObject(self.process, infinite);
        self.closeConsole();
    }

    fn closeConsole(self: *WindowsPty) void {
        if (!self.console_closed.swap(true, .acq_rel)) ClosePseudoConsole(self.console);
    }

    pub fn write(self: *WindowsPty, bytes: []const u8) void {
        var rest = bytes;
        while (rest.len > 0) {
            var wrote: DWORD = 0;
            if (!WriteFile(self.input, rest.ptr, @intCast(@min(rest.len, std.math.maxInt(DWORD))), &wrote, null).toBool()) return;
            rest = rest[wrote..];
        }
    }

    pub fn resize(self: *WindowsPty, cols: u16, rows: u16) void {
        if (!self.console_closed.load(.acquire)) _ = ResizePseudoConsole(self.console, coord(cols, rows));
    }

    pub fn destroy(self: *WindowsPty) void {
        self.stopping.store(true, .release);
        _ = TerminateProcess(self.process, 1);
        self.waiter.join();
        self.closeConsole();
        self.reader.join();
        _ = CloseHandle(self.input);
        _ = CloseHandle(self.output);
        _ = CloseHandle(self.process);
        DeleteProcThreadAttributeList(self.attributes.ptr);
        self.allocator.free(self.attributes);
        self.allocator.destroy(self);
    }
};

const testing = std.testing;

/// Collects what the reader thread hands over, through a mailbox as the
/// editor does.
const Collector = struct {
    mailbox: @import("mailbox.zig").Mailbox(?[]u8),
    text: std.ArrayList(u8) = .empty,
    ended: bool = false,

    fn onOutput(context: *anyopaque, bytes: ?[]const u8) void {
        const self: *Collector = @ptrCast(@alignCast(context));
        const copy = if (bytes) |some| testing.allocator.dupe(u8, some) catch return else null;
        self.mailbox.post(copy) catch if (copy) |some| testing.allocator.free(some);
    }

    /// Takes output until `part` shows up; null waits for the shell to end.
    /// Fails after 10 seconds.
    fn waitFor(self: *Collector, part: ?[]const u8) !void {
        const clock: std.Io.Clock = .awake;
        const deadline = clock.now(testing.io).addDuration(.fromMilliseconds(10_000));
        while (if (part) |text| std.mem.indexOf(u8, self.text.items, text) == null else !self.ended) {
            if (self.ended or clock.now(testing.io).nanoseconds > deadline.nanoseconds) return error.TestUnexpectedResult;
            const posted = self.mailbox.take() orelse {
                std.Thread.yield() catch {};
                continue;
            };
            const bytes = posted orelse {
                self.ended = true;
                continue;
            };
            defer testing.allocator.free(bytes);
            try self.text.appendSlice(testing.allocator, bytes);
        }
    }

    fn deinit(self: *Collector) void {
        while (self.mailbox.take()) |posted| if (posted) |bytes| testing.allocator.free(bytes);
        self.mailbox.deinit();
        self.text.deinit(testing.allocator);
    }
};

fn noWake() void {}

test "a real shell: output, input, resize, exit" {
    var collector: Collector = .{ .mailbox = .{ .allocator = testing.allocator, .io = testing.io, .wake = noWake } };
    defer collector.deinit();
    var env = try testing.environ.createMap(testing.allocator);
    defer env.deinit();
    const windows = builtin.os.tag == .windows;
    const pty = try Pty.spawn(testing.allocator, .{
        .shell = if (windows) "cmd.exe" else "/bin/sh",
        .env = &env,
        .cols = 40,
        .rows = 10,
        .context = &collector,
        .on_output = Collector.onOutput,
    });
    defer pty.destroy();

    pty.write(if (windows) "echo %TERM%-hello\r" else "echo $TERM-$((40+2))\r");
    // cmd.exe has no TERM of its own; the other shells get ours.
    try collector.waitFor(if (windows) "-hello" else "xterm-256color-42");
    pty.resize(50, 12);
    if (!windows) {
        pty.write("stty size\r");
        try collector.waitFor("12 50");
    }
    pty.write("exit\r");
    try collector.waitFor(null);
}

test "the shell gets back signals the editor ignores" {
    if (builtin.os.tag != .linux) return error.SkipZigTest; // reads /proc
    // As when the editor is started in the background.
    const posix = std.posix;
    const ignore: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.IGN }, .mask = posix.sigemptyset(), .flags = 0 };
    var old: posix.Sigaction = undefined;
    posix.sigaction(.INT, &ignore, &old);
    defer posix.sigaction(.INT, &old, null);

    var collector: Collector = .{ .mailbox = .{ .allocator = testing.allocator, .io = testing.io, .wake = noWake } };
    defer collector.deinit();
    const pty = try Pty.spawn(testing.allocator, .{ .shell = "/bin/sh", .context = &collector, .on_output = Collector.onOutput });
    defer pty.destroy();

    // A program the shell runs ignores no signal.
    pty.write("grep Sig''Ign /proc/self/status\r");
    try collector.waitFor("SigIgn:\t0000000000000000");
}
