// SPDX-License-Identifier: GPL-2.0-or-later
//! What one console copies, the same user's other consoles can paste (`shared-clipboard`).
//!
//! A console is a process of its own, so the text goes through a file in /run, which is memory:
//! one for each user, readable by root alone, the consoles being root's. Every console a user is
//! logged in on holds a shared lock for them, and the last to let go removes the text.

const std = @import("std");
const builtin = @import("builtin");
const sys = @import("sys.zig");
const fallback = @import("fallback.zig");

const linux = std.os.linux;
extern fn flock(fd: c_int, operation: c_int) c_int;
const lock_shared = 1;
const lock_exclusive = 2;
const lock_nonblock = 4;

/// The largest text shared; what a program may put there (OSC 52) is the same.
pub const max_bytes = 1 << 20;

/// Tests keep their files elsewhere.
pub var test_dir: []const u8 = "";

fn path(buf: []u8, uid: u32, suffix: []const u8) ?[:0]const u8 {
    const dir = if (builtin.is_test and test_dir.len > 0) test_dir else fallback.state_dir;
    return std.fmt.bufPrintSentinel(buf, "{s}/clipboard-{d}{s}", .{ dir, uid, suffix }, 0) catch null;
}

pub const Clipboard = struct {
    /// The lock that says a session of this user is here; -1 while none is.
    lock: i32 = -1,
    uid: u32 = 0,

    pub fn held(self: *const Clipboard) bool {
        return self.lock >= 0;
    }

    /// Takes part in `uid`'s clipboard, or in nobody's.
    pub fn join(self: *Clipboard, uid: ?u32) void {
        if (self.held() and uid != null and uid.? == self.uid) return;
        self.leave();
        const u = uid orelse return;
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        const name = path(&pb, u, ".lock") orelse return;
        const dir = if (builtin.is_test and test_dir.len > 0) test_dir else fallback.state_dir;
        var db: [std.fs.max_path_bytes]u8 = undefined;
        if (std.fmt.bufPrintSentinel(&db, "{s}", .{dir}, 0)) |z| {
            _ = linux.mkdir(z.ptr, 0o755); // there already, as a rule
        } else |_| return;
        const fd = linux.open(name.ptr, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true, .NOFOLLOW = true }, 0o600);
        if (linux.errno(fd) != .SUCCESS) return;
        if (flock(@intCast(fd), lock_shared | lock_nonblock) != 0) {
            _ = sys.close(@intCast(fd));
            return;
        }
        self.* = .{ .lock = @intCast(fd), .uid = u };
    }

    /// The last console a user leaves takes their text with it.
    pub fn leave(self: *Clipboard) void {
        if (!self.held()) return;
        if (flock(self.lock, lock_exclusive | lock_nonblock) == 0) self.forget();
        _ = sys.close(self.lock);
        self.* = .{};
    }

    fn forget(self: *const Clipboard) void {
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        if (path(&pb, self.uid, "")) |name| _ = linux.unlink(name.ptr);
    }

    /// Offers `text` to the others. Text that cannot be offered takes the older one away, so that
    /// a paste never gives something copied before it.
    pub fn put(self: *const Clipboard, text: []const u8) void {
        if (!self.held()) return;
        if (!self.write(text)) self.forget();
    }

    fn write(self: *const Clipboard, text: []const u8) bool {
        if (text.len == 0 or text.len > max_bytes) return false;
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        var tb: [std.fs.max_path_bytes]u8 = undefined;
        var sb: [32]u8 = undefined;
        const name = path(&pb, self.uid, "") orelse return false;
        const suffix = std.fmt.bufPrint(&sb, ".{d}.tmp", .{linux.getpid()}) catch return false;
        const tmp = path(&tb, self.uid, suffix) orelse return false;
        _ = linux.unlink(tmp.ptr);
        // Made new and closed to everyone else from the start.
        const fd = linux.open(tmp.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true }, 0o600);
        if (linux.errno(fd) != .SUCCESS) return false;
        var rest = text;
        while (rest.len > 0) {
            const n = linux.write(@intCast(fd), rest.ptr, rest.len);
            if (linux.errno(n) == .INTR) continue;
            if (linux.errno(n) != .SUCCESS) break;
            rest = rest[n..];
        }
        _ = sys.close(@intCast(fd));
        if (rest.len == 0 and linux.errno(linux.rename(tmp.ptr, name.ptr)) == .SUCCESS) return true;
        _ = linux.unlink(tmp.ptr);
        return false;
    }

    /// The text last copied on any of the user's consoles, the caller's to wipe and free.
    pub fn get(self: *const Clipboard, gpa: std.mem.Allocator) ?[]u8 {
        if (!self.held()) return null;
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        const name = path(&pb, self.uid, "") orelse return null;
        return sys.readFile(gpa, name, max_bytes) catch null;
    }
};

test "consoles of one user share what is copied, until the last of them leaves" {
    const a = std.testing.allocator;
    var db: [96]u8 = undefined;
    test_dir = sys.testPath(&db, "clipboard");
    var one: Clipboard = .{};
    var two: Clipboard = .{};
    var other: Clipboard = .{};
    defer {
        one.leave();
        two.leave();
        other.leave();
        var pb: [std.fs.max_path_bytes]u8 = undefined;
        for ([_]u32{ 1000, 1001 }) |u| {
            if (path(&pb, u, ".lock")) |name| _ = linux.unlink(name.ptr);
        }
        var zb: [96]u8 = undefined;
        if (std.fmt.bufPrintSentinel(&zb, "{s}", .{test_dir}, 0)) |z| {
            _ = linux.rmdir(z.ptr);
        } else |_| {}
        test_dir = "";
    }
    one.join(1000);
    two.join(1000);
    other.join(1001);
    try std.testing.expect(one.held() and two.held() and other.held());

    one.put("from the first");
    const got = two.get(a) orelse return error.NothingShared;
    defer a.free(got);
    try std.testing.expectEqualStrings("from the first", got);
    try std.testing.expect(other.get(a) == null); // another user's
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    try std.testing.expectEqual(@as(u16, 0o600), sys.modeOf(path(&pb, 1000, "").?, false) & 0o777);

    one.join(null); // logged out here, still in on the other
    const still = two.get(a) orelse return error.GoneTooSoon;
    a.free(still);
    two.leave();
    one.join(1000);
    try std.testing.expect(one.get(a) == null);
}
