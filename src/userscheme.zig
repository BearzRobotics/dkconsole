// SPDX-License-Identifier: GPL-2.0-or-later
//! Colour schemes from files: the one the `color-scheme` setting names, found as `NAME.toml` in
//! the user's directory, then the administrator's, then the distribution's, before the built-in
//! schemes (dkterm's `schemefiles`, see termcore-schemes(7)). Only the scheme asked for is read, so
//! the console never lists a directory that belongs to a user.
//!
//! A user's file is read with that user's rights (`sys.readFileAs`), as every other file of theirs
//! is. The system directories belong to root and are read directly.

const std = @import("std");
const termcore = @import("termcore");
const sys = @import("sys.zig");

const sf = termcore.schemefiles;
const log = std.log.scoped(.scheme);

pub const Scheme = termcore.schemes.Scheme;

/// A scheme's name: what a file name may be and what the name key of a file may be. No `/`, so a
/// name cannot lead out of the directory.
pub fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > sf.max_name_len) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    return true;
}

pub const Owner = struct { uid: u32, gid: u32, home: []const u8 };

/// `name`'s colours: from the first of the user's, `/etc/dkterm/schemes`'s and
/// `/usr/share/dkterm/schemes`'s files that holds a good one, else the built-in scheme of that name,
/// else the default. A file that cannot be read or used is passed over and logged.
pub fn resolve(allocator: std.mem.Allocator, name: []const u8, owner: ?Owner, system_dirs: []const []const u8) Scheme {
    return fromFiles(allocator, name, owner, system_dirs) orelse termcore.schemes.scheme(name);
}

/// Whether `name` is a scheme at all: a built-in one, or a good file as `resolve` looks for it.
pub fn known(allocator: std.mem.Allocator, name: []const u8, owner: ?Owner, system_dirs: []const []const u8) bool {
    for (termcore.schemes.names) |n| if (std.ascii.eqlIgnoreCase(n, name)) return true;
    return fromFiles(allocator, name, owner, system_dirs) != null;
}

fn fromFiles(allocator: std.mem.Allocator, name: []const u8, owner: ?Owner, system_dirs: []const []const u8) ?Scheme {
    if (!validName(name)) return null;
    if (owner) |o| if (fromUser(allocator, name, o)) |s| return s;
    // `system_dirs` lists the lowest precedence first.
    var i = system_dirs.len;
    while (i > 0) {
        i -= 1;
        if (fromDir(allocator, name, system_dirs[i])) |s| return s;
    }
    return null;
}

fn fromUser(allocator: std.mem.Allocator, name: []const u8, o: Owner) ?Scheme {
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    // The console has no user environment: `$XDG_CONFIG_HOME` is not looked at, as for the user's settings.
    const dir = sf.userDir(&dir_buf, o.home, null) orelse return null;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/{s}.toml", .{ dir, name }) catch return null;
    const bytes = sys.readFileAs(allocator, o.uid, o.gid, path, sf.max_file_bytes) catch |e| return failed(path, e);
    defer allocator.free(bytes);
    return fromBytes(allocator, bytes, name, path);
}

fn fromDir(allocator: std.mem.Allocator, name: []const u8, dir: []const u8) ?Scheme {
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&path_buf, "{s}/{s}.toml", .{ dir, name }) catch return null;
    const bytes = sys.readFile(allocator, path, sf.max_file_bytes) catch |e| return failed(path, e);
    defer allocator.free(bytes);
    return fromBytes(allocator, bytes, name, path);
}

fn failed(path: []const u8, e: sys.ReadError) ?Scheme {
    // No such file is the usual answer: most schemes are built in.
    if (e != error.NotFound) log.warn("{s}: not used ({s})", .{ path, @errorName(e) });
    return null;
}

fn fromBytes(allocator: std.mem.Allocator, bytes: []const u8, name: []const u8, path: []const u8) ?Scheme {
    var diag: @import("toml").Diagnostic = .{};
    const custom = sf.parse(allocator, bytes, name, &diag) catch |e| {
        if (e == error.NotToml)
            log.warn("{s}: not used (not valid TOML, {d}:{d}: {s})", .{ path, diag.line, diag.column, diag.message })
        else
            log.warn("{s}: not used ({s})", .{ path, @errorName(e) });
        return null;
    };
    return custom.scheme;
}

/// The names of the scheme files in `system_dirs` and in `home`'s own directory, for a menu: sorted,
/// each once, without the built-in names (those are listed anyway). The caller frees each and the list.
pub fn fileNames(allocator: std.mem.Allocator, home: ?[]const u8, system_dirs: []const []const u8, out: *std.ArrayList([]u8)) void {
    var user_dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (home) |h| if (sf.userDir(&user_dir_buf, h, null)) |d| addNames(allocator, d, out);
    for (system_dirs) |d| addNames(allocator, d, out);
    std.mem.sort([]u8, out.items, {}, struct {
        fn less(_: void, a: []u8, b: []u8) bool {
            return std.ascii.lessThanIgnoreCase(a, b);
        }
    }.less);
}

fn addNames(allocator: std.mem.Allocator, dir: []const u8, out: *std.ArrayList([]u8)) void {
    var z: [std.fs.max_path_bytes]u8 = undefined;
    const path = sys.pathZ(&z, dir) orelse return;
    const d = std.c.opendir(path.ptr) orelse return;
    defer _ = std.c.closedir(d);
    next: while (std.c.readdir(d)) |entry| {
        const file = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&entry.name)), 0);
        if (!std.mem.endsWith(u8, file, ".toml")) continue;
        const stem = file[0 .. file.len - ".toml".len];
        if (!validName(stem)) continue;
        for (termcore.schemes.names) |n| if (std.ascii.eqlIgnoreCase(n, stem)) continue :next;
        for (out.items) |have| if (std.ascii.eqlIgnoreCase(have, stem)) continue :next;
        const copy = allocator.dupe(u8, stem) catch return;
        out.append(allocator, copy) catch {
            allocator.free(copy);
            return;
        };
    }
}

// ---- tests ---------------------------------------------------------------

const testing = std.testing;

const body =
    \\background = "#102030"
    \\foreground = "#d0d0d0"
    \\ansi = ["#000000", "#cc0000", "#00cc00", "#cccc00", "#0000cc", "#cc00cc", "#00cccc", "#cccccc",
    \\        "#555555", "#ff5555", "#55ff55", "#ffff55", "#5555ff", "#ff55ff", "#55ffff", "#ffffff"]
    \\
;

const rest = body["background = \"#102030\"\n".len..];

fn with_background(comptime color: []const u8) []const u8 {
    return "background = \"" ++ color ++ "\"\n" ++ rest;
}

/// A directory made for this run, named with the process id: one that was there already (a name another
/// user planted in /tmp, a link) fails the test and is not written into.
fn scratchDir(comptime tag: []const u8) ![]const u8 {
    // One buffer for each tag: naming the tag in the struct makes the type differ with it.
    const Dir = struct {
        const name = tag;
        var buf: [96]u8 = undefined;
    };
    const path = try std.fmt.bufPrintSentinel(&Dir.buf, "/tmp/dkconsole-userscheme-{d}-" ++ tag, .{std.os.linux.getpid()}, 0);
    if (std.c.mkdir(path.ptr, 0o700) != 0) return error.TestUnexpectedResult;
    return path;
}

fn put(dir: []const u8, name: []const u8, text: []const u8) !void {
    var b: [128]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&b, "{s}/{s}", .{ dir, name }, 0);
    _ = std.c.unlink(path.ptr); // a run before this one left it
    try sys.writePrivateFile(path, text);
}

test "a scheme name is letters, digits, - and _" {
    try testing.expect(validName("nord"));
    try testing.expect(validName("My_scheme-2"));
    try testing.expect(!validName(""));
    try testing.expect(!validName("../etc/passwd"));
    try testing.expect(!validName("a/b"));
    try testing.expect(!validName("a b"));
    const long: [49]u8 = @splat('a');
    try testing.expect(!validName(&long));
}

test "a file in a system directory beats a built-in scheme, /etc beats /usr/share, and others fall through" {
    const a = testing.allocator;
    const share = try scratchDir("share");
    const etc = try scratchDir("etc");
    try put(share, "nord.toml", body);
    try put(share, "both.toml", body);
    try put(etc, "both.toml", with_background("#aabbcc"));
    try put(share, "broken.toml", "background = ");
    const dirs = [_][]const u8{ share, etc };

    try testing.expectEqual(@as(u24, 0x102030), resolve(a, "nord", null, &dirs).background);
    try testing.expectEqual(@as(u24, 0xAABBCC), resolve(a, "both", null, &dirs).background);
    // No file: the built-in scheme, and the default for a name nobody has.
    try testing.expectEqual(@as(u24, 0xC50F1F), resolve(a, "campbell", null, &dirs).ansi[1]);
    try testing.expectEqual(@as(u24, 0xAA0000), resolve(a, "nowhere", null, &dirs).ansi[1]);
    // A broken file is passed over, not used half.
    try testing.expectEqual(@as(u24, 0xAA0000), resolve(a, "broken", null, &dirs).ansi[1]);
    // A name that is a path never leaves the directory.
    var escape: [160]u8 = undefined;
    const via = try std.fmt.bufPrint(&escape, "../{s}/nord", .{std.fs.path.basename(share)});
    try testing.expectEqual(@as(u24, 0xAA0000), resolve(a, via, null, &dirs).ansi[1]);
}

test "known says whether a scheme is built in or a good file" {
    const a = testing.allocator;
    const dir = try scratchDir("known");
    try put(dir, "mine.toml", body);
    try put(dir, "broken.toml", "background = ");
    const dirs = [_][]const u8{dir};
    try testing.expect(known(a, "Nord", null, &dirs));
    try testing.expect(known(a, "mine", null, &dirs));
    try testing.expect(!known(a, "broken", null, &dirs));
    try testing.expect(!known(a, "nowhere", null, &dirs));
    try testing.expect(!known(a, "../x", null, &dirs));
}

test "fileNames lists each scheme file once, sorted, without built-in names and bad names" {
    const a = testing.allocator;
    const one = try scratchDir("names-one");
    const two = try scratchDir("names-two");
    try put(one, "zeta.toml", body);
    try put(one, "Alpha.toml", body);
    try put(two, "alpha.toml", body);
    try put(two, "nord.toml", body);
    try put(two, "bad name.toml", body);
    try put(two, "notes.txt", body);
    var list: std.ArrayList([]u8) = .empty;
    defer {
        for (list.items) |n| a.free(n);
        list.deinit(a);
    }
    fileNames(a, null, &.{ one, two }, &list);
    try testing.expectEqual(@as(usize, 2), list.items.len);
    try testing.expectEqualStrings("Alpha", list.items[0]);
    try testing.expectEqualStrings("zeta", list.items[1]);
}

test "a user's file comes first, and is read as that user" {
    const a = testing.allocator;
    const share = try scratchDir("u-share");
    try put(share, "mine.toml", body);
    const home = try scratchDir("home");
    var b: [128]u8 = undefined;
    for ([_][]const u8{ ".config", ".config/dkterm", ".config/dkterm/schemes" }) |d|
        _ = std.c.mkdir((try std.fmt.bufPrintSentinel(&b, "{s}/{s}", .{ home, d }, 0)).ptr, 0o700);
    var sd: [128]u8 = undefined;
    const sdir = try std.fmt.bufPrint(&sd, "{s}/.config/dkterm/schemes", .{home});
    try put(sdir, "mine.toml", with_background("#010203"));
    const owner: Owner = .{ .uid = std.c.geteuid(), .gid = std.c.getegid(), .home = home };
    const dirs = [_][]const u8{share};

    try testing.expectEqual(@as(u24, 0x010203), resolve(a, "mine", owner, &dirs).background);
    // Nobody logged in: the system's file.
    try testing.expectEqual(@as(u24, 0x102030), resolve(a, "mine", null, &dirs).background);
    // The user has no such file: the system's.
    try put(share, "theirs.toml", body);
    try testing.expectEqual(@as(u24, 0x102030), resolve(a, "theirs", owner, &dirs).background);
}
