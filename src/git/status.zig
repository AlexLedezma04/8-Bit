//! Reads `git status --porcelain=v1 -z`: the branch, and what changed in the
//! index and the work tree. Also the commands that stage, unstage and
//! discard a whole file.
const std = @import("std");

/// The arguments that print what `parse` reads: every file on its own, and
/// a renamed one as a deleted and a new file. Ignored folders stay whole.
pub const args = [_][]const u8{ "status", "--porcelain=v1", "-z", "--branch", "--no-renames", "--untracked-files=all", "--ignored=matching" };

/// The paths of the files go after these.
pub const stage = [_][]const u8{ "add", "--" };
pub const unstage = [_][]const u8{ "reset", "-q", "--" };

/// Every change, untracked files too.
pub const stage_all = [_][]const u8{ "add", "-A" };
pub const unstage_all = [_][]const u8{ "reset", "-q" };

/// Makes a file what it is at HEAD, staged or not. A new file is deleted.
pub fn discardArgs(entry: Entry) [4][]const u8 {
    if (entry.index == '?') return .{ "clean", "-fdq", "--", entry.path };
    if (entry.index == 'A' and entry.kind() != .conflict) return .{ "rm", "-fq", "--", entry.path };
    return .{ "checkout", "HEAD", "--", entry.path };
}

pub const Kind = enum { modified, added, deleted, untracked, ignored, conflict };

/// The letter shown next to a file.
pub fn letter(kind: Kind) u8 {
    return switch (kind) {
        .modified => 'M',
        .added => 'A',
        .deleted => 'D',
        .untracked => 'U',
        .ignored => 'I',
        .conflict => 'C',
    };
}

/// One column of `git status`.
fn kindOf(column: u8) Kind {
    return switch (column) {
        'A' => .added,
        'D' => .deleted,
        '?' => .untracked,
        '!' => .ignored,
        'U' => .conflict,
        else => .modified,
    };
}

pub const Entry = struct {
    /// Relative to the root of the repository, with `/`. An ignored folder
    /// is one entry that ends with `/`.
    path: []const u8,
    /// The index column and the work tree column of `git status`.
    index: u8,
    work: u8,

    /// The next commit has changes of it.
    pub fn isStaged(self: Entry) bool {
        return self.index != ' ' and self.index != '?' and self.index != '!';
    }

    /// It has changes that the next commit lacks.
    pub fn isUnstaged(self: Entry) bool {
        return self.work != ' ' and self.work != '!';
    }

    /// How the file differs from HEAD.
    pub fn kind(self: Entry) Kind {
        if (self.index == 'U' or self.work == 'U' or (self.index == 'A' and self.work == 'A')) return .conflict;
        // A new file that was changed again is still new.
        const new = self.index == 'A' and self.work != 'D';
        return kindOf(if (new or self.work == ' ') self.index else self.work);
    }
};

pub const Status = struct {
    branch: []const u8 = "",
    /// Sorted by path.
    entries: []Entry = &.{},

    /// Reads the output of `args`. The entries point into `bytes`.
    pub fn parse(allocator: std.mem.Allocator, bytes: []const u8) !Status {
        var status: Status = .{};
        var list: std.ArrayList(Entry) = .empty;
        errdefer list.deinit(allocator);
        var records = std.mem.splitScalar(u8, bytes, 0);
        while (records.next()) |record| {
            if (std.mem.startsWith(u8, record, "## ")) {
                status.branch = branchName(record[3..]);
                continue;
            }
            if (record.len < 4) continue;
            try list.append(allocator, .{ .path = record[3..], .index = record[0], .work = record[1] });
        }
        std.mem.sort(Entry, list.items, {}, byPath);
        status.entries = try list.toOwnedSlice(allocator);
        return status;
    }

    pub fn deinit(self: Status, allocator: std.mem.Allocator) void {
        allocator.free(self.entries);
    }

    fn byPath(_: void, a: Entry, b: Entry) bool {
        return std.mem.lessThan(u8, a.path, b.path);
    }

    fn exact(self: Status, path: []const u8) ?Entry {
        const at = std.sort.lowerBound(Entry, self.entries, path, order);
        if (at < self.entries.len and std.mem.eql(u8, self.entries[at].path, path)) return self.entries[at];
        return null;
    }

    fn order(path: []const u8, entry: Entry) std.math.Order {
        return std.mem.order(u8, path, entry.path);
    }

    /// The entry of a file, or of the ignored folder it is in.
    pub fn find(self: Status, path: []const u8) ?Entry {
        if (self.exact(path)) |entry| return entry;
        var end: usize = 0;
        while (std.mem.indexOfScalarPos(u8, path, end, '/')) |slash| : (end = slash + 1) {
            if (self.exact(path[0 .. slash + 1])) |entry| return entry;
        }
        return null;
    }

    /// True when something inside `folder` changed. Ignored files do not count.
    pub fn changedInside(self: Status, folder: []const u8) bool {
        var at = std.sort.lowerBound(Entry, self.entries, folder, order);
        while (at < self.entries.len and std.mem.startsWith(u8, self.entries[at].path, folder)) : (at += 1) {
            const entry = self.entries[at];
            if (entry.path.len > folder.len and entry.path[folder.len] == '/' and entry.index != '!') return true;
        }
        return false;
    }
};

/// "main...origin/main [ahead 1]", "No commits yet on main" -> "main".
fn branchName(line: []const u8) []const u8 {
    var name = line;
    for ([_][]const u8{ "No commits yet on ", "Initial commit on " }) |prefix| {
        if (std.mem.startsWith(u8, name, prefix)) name = name[prefix.len..];
    }
    if (std.mem.indexOf(u8, name, "...")) |end| name = name[0..end];
    if (std.mem.indexOf(u8, name, " [")) |end| name = name[0..end];
    return name;
}

const testing = std.testing;

test "parse reads the branch and every entry, sorted" {
    const out = "## main...origin/main [ahead 1]\x00 M src/b.zig\x00?? dir/y.txt\x00!! zig-out/\x00A  a.txt\x00MM both.txt\x00";
    const status = try Status.parse(testing.allocator, out);
    defer status.deinit(testing.allocator);
    try testing.expectEqualStrings("main", status.branch);
    try testing.expectEqual(@as(usize, 5), status.entries.len);
    try testing.expectEqualStrings("a.txt", status.entries[0].path);
    try testing.expectEqualStrings("src/b.zig", status.entries[3].path);

    const both = status.find("both.txt").?;
    try testing.expect(both.isStaged() and both.isUnstaged());
    const added = status.find("a.txt").?;
    try testing.expect(added.isStaged() and !added.isUnstaged());
    const untracked = status.find("dir/y.txt").?;
    try testing.expect(!untracked.isStaged() and untracked.isUnstaged());
    try testing.expectEqual(@as(?Entry, null), status.find("dir/z.txt"));

    // A file inside an ignored folder.
    try testing.expectEqual(Kind.ignored, status.find("zig-out/bin/8-bit").?.kind());
    try testing.expect(!status.find("zig-out/").?.isUnstaged());

    try testing.expect(status.changedInside("src"));
    try testing.expect(status.changedInside("dir"));
    try testing.expect(!status.changedInside("zig-out"));
    try testing.expect(!status.changedInside("sr"));
}

test "branch names" {
    try testing.expectEqualStrings("main", branchName("No commits yet on main"));
    try testing.expectEqualStrings("dev", branchName("dev"));
    try testing.expectEqualStrings("HEAD (no branch)", branchName("HEAD (no branch)"));
    try testing.expectEqualStrings("x", branchName("x [gone]"));
}

test "the kind of a file, staged or not, and the command that discards it" {
    for ([_]struct { *const [2]u8, Kind, []const u8 }{
        .{ " M", .modified, "checkout" }, .{ "M ", .modified, "checkout" }, .{ "MM", .modified, "checkout" },
        .{ " D", .deleted, "checkout" },  .{ "D ", .deleted, "checkout" },  .{ "MD", .deleted, "checkout" },
        .{ "??", .untracked, "clean" },   .{ "A ", .added, "rm" },          .{ "AM", .added, "rm" },
        .{ "AD", .deleted, "rm" },        .{ "UU", .conflict, "checkout" }, .{ "AA", .conflict, "checkout" },
    }) |case| {
        const columns, const kind, const command = case;
        const entry: Entry = .{ .path = "f", .index = columns[0], .work = columns[1] };
        try testing.expectEqual(kind, entry.kind());
        try testing.expectEqualStrings(command, discardArgs(entry)[0]);
    }
}
