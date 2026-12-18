// SPDX-License-Identifier: GPL-2.0-or-later
//! Finds the font files a console can use (SPEC.md 5.11, *Fonts*): PSF files
//! in the usual console-font directories, and monospace TrueType files under
//! the system font directories. Used by `dkconsole config fonts`.

const std = @import("std");
const ttf = @import("ttf.zig");
const psf = @import("psf.zig");

pub const psf_dirs = [_][:0]const u8{ "/usr/share/consolefonts", "/usr/share/kbd/consolefonts", "/lib/kbd/consolefonts", "/usr/lib/kbd/consolefonts" };
pub const ttf_dirs = [_][:0]const u8{ "/usr/share/fonts", "/usr/local/share/fonts" };

pub fn readFile(allocator: std.mem.Allocator, path: [:0]const u8, max: usize) ?[]u8 {
    const f = std.c.fopen(path, "rb") orelse return null;
    defer _ = std.c.fclose(f);
    var list: std.ArrayList(u8) = .empty;
    var buf: [16384]u8 = undefined;
    while (true) {
        const n = std.c.fread(&buf, 1, buf.len, f);
        if (n == 0) break;
        if (list.items.len + n > max) {
            list.deinit(allocator);
            return null;
        }
        list.appendSlice(allocator, buf[0..n]) catch {
            list.deinit(allocator);
            return null;
        };
    }
    return list.toOwnedSlice(allocator) catch null;
}

extern fn mmap(addr: ?*anyopaque, len: usize, prot: c_int, flags: c_int, fd: c_int, off: c_long) ?*anyopaque;
extern fn munmap(addr: *anyopaque, len: usize) c_int;
extern "c" fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
extern "c" fn close(fd: c_int) c_int;
extern fn lseek(fd: c_int, off: c_long, whence: c_int) c_long;

/// A file read-only in memory, paged in as it is touched: checking whether a
/// font is monospace reads a few tables, not the whole 20 MB of a CJK font.
const Mapped = struct {
    data: []const u8,

    fn map(path: [:0]const u8, max: usize) ?Mapped {
        const fd = open(path.ptr, 0); // O_RDONLY
        if (fd < 0) return null;
        defer _ = close(fd);
        const size = lseek(fd, 0, 2); // SEEK_END
        if (size <= 0 or @as(usize, @intCast(size)) > max) return null;
        const p = mmap(null, @intCast(size), 1, 2, fd, 0) orelse return null; // PROT_READ, MAP_PRIVATE
        if (@intFromPtr(p) == std.math.maxInt(usize)) return null; // MAP_FAILED
        return .{ .data = @as([*]const u8, @ptrCast(p))[0..@intCast(size)] };
    }

    fn unmap(self: Mapped) void {
        _ = munmap(@ptrCast(@constCast(self.data.ptr)), self.data.len);
    }
};

/// Absolute paths, sorted. The caller frees each and the list.
pub fn scan(allocator: std.mem.Allocator) ![][]u8 {
    var out: std.ArrayList([]u8) = .empty;
    errdefer {
        for (out.items) |p| allocator.free(p);
        out.deinit(allocator);
    }
    // /lib is often a link to /usr/lib: a directory is listed once.
    var seen: [psf_dirs.len]u64 = undefined;
    for (psf_dirs, 0..) |dir, i| {
        seen[i] = inode(dir);
        if (seen[i] != 0 and std.mem.indexOfScalar(u64, seen[0..i], seen[i]) != null) continue;
        try walk(allocator, dir, 0, false, &out);
    }
    for (ttf_dirs) |dir| try walk(allocator, dir, 0, true, &out);
    std.mem.sort([]u8, out.items, {}, struct {
        fn lt(_: void, a: []u8, b: []u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    return out.toOwnedSlice(allocator);
}

/// The directory's inode number, 0 when there is none.
fn inode(dir: [:0]const u8) u64 {
    const linux = std.os.linux;
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, dir.ptr, 0, .{ .INO = true }, &st)) != .SUCCESS) return 0;
    return st.ino;
}

fn walk(allocator: std.mem.Allocator, dir: [:0]const u8, depth: u32, want_ttf: bool, out: *std.ArrayList([]u8)) !void {
    const d = std.c.opendir(dir.ptr) orelse return;
    defer _ = std.c.closedir(d);
    while (std.c.readdir(d)) |ent| {
        const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&ent.name)), 0);
        if (name.len == 0 or name[0] == '.') continue;
        var pbuf: [1024:0]u8 = undefined;
        const path = std.fmt.bufPrintSentinel(&pbuf, "{s}/{s}", .{ dir, name }, 0) catch continue;
        if (ent.type == std.c.DT.DIR) {
            if (want_ttf and depth < 3) try walk(allocator, path, depth + 1, want_ttf, out);
            continue;
        }
        if (want_ttf) {
            if (!std.ascii.endsWithIgnoreCase(name, ".ttf") and !std.ascii.endsWithIgnoreCase(name, ".otf")) continue;
            const mapped = Mapped.map(path, 64 << 20) orelse continue;
            defer mapped.unmap();
            const data = mapped.data;
            if (!ttf.looksLikeTrueType(data) or !ttf.isMonospace(data)) continue;
            // CFF outlines are not read.
            var face = ttf.Face.init(allocator, data, 16) catch continue;
            face.deinit();
        } else if (!std.mem.endsWith(u8, name, ".psf") and !std.mem.endsWith(u8, name, ".psfu") and !std.mem.endsWith(u8, name, ".psf.gz") and !std.mem.endsWith(u8, name, ".psfu.gz")) continue;
        try out.append(allocator, try allocator.dupe(u8, path));
    }
}

test "scan does not fail on missing directories" {
    const list = try scan(std.testing.allocator);
    for (list) |p| std.testing.allocator.free(p);
    std.testing.allocator.free(list);
}

test "console fonts in a directory are listed, and other files are not" {
    const a = std.testing.allocator;
    const sys = @import("sys.zig");
    var nb: [64]u8 = undefined;
    const dir = sys.testPath(&nb, "fonts");
    sys.makeDir(dir);
    var fb: [96]u8 = undefined;
    var tb: [96]u8 = undefined;
    const font = try std.fmt.bufPrintSentinel(&fb, "{s}/a.psfu.gz", .{dir}, 0);
    const other = try std.fmt.bufPrintSentinel(&tb, "{s}/readme.txt", .{dir}, 0);
    defer {
        _ = sys.unlink(font.ptr);
        _ = sys.unlink(other.ptr);
        _ = std.os.linux.rmdir(dir.ptr);
    }
    try sys.writeFileAtomic(font, "x");
    try sys.writeFileAtomic(other, "x");
    var out: std.ArrayList([]u8) = .empty;
    defer {
        for (out.items) |p| a.free(p);
        out.deinit(a);
    }
    try walk(a, dir, 0, false, &out);
    try std.testing.expectEqual(@as(usize, 1), out.items.len);
    try std.testing.expectEqualStrings(font, out.items[0]);
}
