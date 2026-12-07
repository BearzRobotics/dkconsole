// SPDX-License-Identifier: GPL-2.0-or-later
//! Which TERM names the login can be given. A program reads the terminal's
//! capabilities from the terminfo entry TERM names (SPEC.md, DKC-070), so a
//! name with no entry on this system leaves `ls`, `vi` and `tmux` guessing.

const std = @import("std");
const sys = @import("sys.zig");

/// Where ncurses looks for entries, after $TERMINFO.
pub const dirs = [_][]const u8{ "/etc/terminfo", "/usr/share/terminfo", "/lib/terminfo", "/usr/lib/terminfo", "/usr/local/share/terminfo" };

/// What the login falls back to, best first, when the configured name has no
/// entry. `linux` is last: it is the kernel console's own, with 16 colours and no
/// truecolor, and it is installed nearly everywhere.
pub const fallbacks = [_][]const u8{ "xterm-256color", "xterm", "linux" };

/// A TERM name is what terminfo files are named: letters, digits and `.+_-`,
/// and not so long or odd that it could name a path.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '.', '+', '_', '-' => {},
        else => return false,
    };
    return name[0] != '.' and name[0] != '-';
}

/// Whether some terminfo directory has an entry for `name`, in the layout
/// ncurses uses: `<dir>/x/xterm`, or `<dir>/78/xterm` on case-insensitive disks.
pub fn exists(name: []const u8) bool {
    return existsIn(&dirs, name);
}

fn existsIn(where: []const []const u8, name: []const u8) bool {
    if (!validName(name)) return false;
    var buf: [256]u8 = undefined;
    for (where) |d| {
        const plain = std.fmt.bufPrint(&buf, "{s}/{c}/{s}", .{ d, name[0], name }) catch continue;
        if (sys.exists(plain)) return true;
        const hex = std.fmt.bufPrint(&buf, "{s}/{x:0>2}/{s}", .{ d, name[0], name }) catch continue;
        if (sys.exists(hex)) return true;
    }
    return false;
}

/// The name to give the login: `wanted` if it has an entry, else the first
/// fallback that does. When nothing is installed (a system with no terminfo
/// at all) `wanted` is kept, because nothing better exists to name.
pub fn choose(wanted: []const u8) []const u8 {
    if (exists(wanted)) return wanted;
    for (fallbacks) |f| if (exists(f)) return f;
    return wanted;
}

const testing = std.testing;

test "valid names" {
    try testing.expect(validName("xterm-256color"));
    try testing.expect(validName("linux"));
    try testing.expect(validName("xterm+256color"));
    try testing.expect(!validName(""));
    try testing.expect(!validName("../etc/passwd"));
    try testing.expect(!validName("-x"));
    try testing.expect(!validName("a b"));
    const long: [65]u8 = @splat('a');
    try testing.expect(!validName(&long));
}

test "a name with no entry is not found" {
    try testing.expect(!exists("no-such-terminal-name"));
    try testing.expect(!exists("../x"));
}

test "an entry is found in either directory layout" {
    var nb: [64]u8 = undefined;
    const dir = sys.testPath(&nb, "terminfo");
    var b: [4][96]u8 = undefined;
    const letter = try std.fmt.bufPrintSentinel(&b[0], "{s}/x", .{dir}, 0);
    const hex = try std.fmt.bufPrintSentinel(&b[1], "{s}/76", .{dir}, 0);
    const one = try std.fmt.bufPrintSentinel(&b[2], "{s}/x/xterm", .{dir}, 0);
    const two = try std.fmt.bufPrintSentinel(&b[3], "{s}/76/vt100", .{dir}, 0);
    for ([_][:0]const u8{ dir, letter, hex }) |d| sys.makeDir(d);
    defer {
        for ([_][:0]const u8{ one, two }) |f| _ = sys.unlink(f.ptr);
        for ([_][:0]const u8{ letter, hex, dir }) |d| _ = std.os.linux.rmdir(d.ptr);
    }
    try sys.writeFileAtomic(one, "x");
    try sys.writeFileAtomic(two, "x");
    try testing.expect(existsIn(&.{dir}, "xterm"));
    try testing.expect(existsIn(&.{dir}, "vt100"));
    try testing.expect(!existsIn(&.{dir}, "linux"));
}
