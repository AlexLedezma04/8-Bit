//! Picks a file's grammar from the loaded ones: by file name (`Makefile`),
//! then extension, then the program after `#!` on the first line. Grammars
//! that share an extension are told apart by their hints.
const std = @import("std");
const Rules = @import("grammar.zig").Rules;

/// Bytes at the start of a file that hints are looked for in.
pub const head_size = 1024;

/// `head` is the start of the file, up to `head_size` bytes.
pub fn detect(languages: []const Rules, path: []const u8, head: []const u8) ?*const Rules {
    const name = std.fs.path.basename(path);
    for (languages) |*rules| {
        if (anyEql(rules.grammar.file_names, name)) return rules;
    }
    const dot = std.mem.findScalarLast(u8, name, '.') orelse name.len;
    if (dot > 0 and dot + 1 < name.len) {
        var fallback: ?*const Rules = null;
        for (languages) |*rules| {
            if (!anyEql(rules.grammar.extensions, name[dot + 1 ..])) continue;
            if (rules.grammar.hints.len == 0) fallback = fallback orelse rules;
            for (rules.grammar.hints) |hint| if (std.mem.find(u8, head, hint) != null) return rules;
        }
        if (fallback) |rules| return rules;
    }
    const first_line = head[0 .. std.mem.findScalar(u8, head, '\n') orelse head.len];
    const program = shebang(first_line) orelse return null;
    for (languages) |*rules| for (rules.grammar.shebangs) |word| {
        if (std.mem.startsWith(u8, program, word)) return rules;
    };
    return null;
}

pub fn byName(languages: []const Rules, name: []const u8) ?*const Rules {
    for (languages) |*rules| if (std.ascii.eqlIgnoreCase(rules.grammar.name, name)) return rules;
    return null;
}

/// Points each string's `language` at its rules, once all are loaded. A
/// name that is not found leaves a plain string.
pub fn link(arena: std.mem.Allocator, languages: []Rules) !void {
    for (languages) |*rules| {
        const inside = try arena.alloc(?*const Rules, rules.grammar.strings.len);
        for (inside, rules.grammar.strings) |*found, q| found.* = if (q.language.len > 0) byName(languages, q.language) else null;
        rules.inside = inside;
    }
}

fn anyEql(list: []const []const u8, text: []const u8) bool {
    for (list) |item| if (std.ascii.eqlIgnoreCase(item, text)) return true;
    return false;
}

/// `python3` from `#!/usr/bin/python3` or `#!/usr/bin/env python3`.
fn shebang(line: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, line, "#!")) return null;
    var words = std.mem.tokenizeAny(u8, line[2..], " \t\r");
    const first = std.fs.path.basenamePosix(words.next() orelse return null);
    if (!std.mem.eql(u8, first, "env")) return first;
    while (words.next()) |word| if (word[0] != '-') return word;
    return null;
}

const testing = std.testing;

test "file name, then extension, then shebang" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const languages = [_]Rules{
        try Rules.init(a, .{ .name = "Makefile", .file_names = &.{ "Makefile", "GNUmakefile" }, .extensions = &.{"mk"} }),
        try Rules.init(a, .{ .name = "Python", .extensions = &.{ "py", "pyw" }, .shebangs = &.{"python"} }),
        try Rules.init(a, .{ .name = "Shell", .extensions = &.{"sh"}, .shebangs = &.{ "sh", "bash" } }),
        try Rules.init(a, .{ .name = "Perl", .extensions = &.{"pl"} }),
        try Rules.init(a, .{ .name = "Prolog", .extensions = &.{"pl"}, .hints = &.{":-"} }),
    };
    // A shared extension: the hint picks, else the grammar without hints.
    try testing.expectEqualStrings("Prolog", detect(&languages, "a.pl", "x.\nfoo :- bar.").?.grammar.name);
    try testing.expectEqualStrings("Perl", detect(&languages, "a.pl", "my $x = 1;").?.grammar.name);
    try testing.expectEqualStrings("Makefile", detect(&languages, "src/makefile", "").?.grammar.name);
    try testing.expectEqualStrings("Makefile", detect(&languages, "rules.MK", "").?.grammar.name);
    try testing.expectEqualStrings("Python", detect(&languages, "/a.b/tool.py", "#!/bin/sh").?.grammar.name);
    try testing.expectEqualStrings("Python", detect(&languages, "tool", "#!/usr/bin/env -S python3 -u").?.grammar.name);
    try testing.expectEqualStrings("Shell", detect(&languages, "run", "#! /bin/bash").?.grammar.name);
    try testing.expectEqual(@as(?*const Rules, null), detect(&languages, "notes.txt", "hello"));
    try testing.expectEqual(@as(?*const Rules, null), detect(&languages, ".py", ""));
    try testing.expectEqualStrings("Shell", byName(&languages, "shell").?.grammar.name);
}

test "link points a string's language at its rules" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var languages = [_]Rules{
        try Rules.init(a, .{ .name = "Host", .strings = &.{ .{ .start = "'" }, .{ .start = "\"", .language = "sql" }, .{ .start = "`", .language = "Nope" } } }),
        try Rules.init(a, .{ .name = "SQL" }),
    };
    try link(a, &languages);
    try testing.expectEqual(@as(?*const Rules, null), languages[0].inside[0]);
    try testing.expectEqual(@as(?*const Rules, &languages[1]), languages[0].inside[1]);
    try testing.expectEqual(@as(?*const Rules, null), languages[0].inside[2]);
}
