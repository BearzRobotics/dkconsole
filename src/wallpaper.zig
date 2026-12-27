// SPDX-License-Identifier: GPL-2.0-or-later
//! Reads, decodes and scales `background-image` in a child process. The disk it is on may take
//! its time (one mounted on first use, a sleeping one, a network share), and the console has a
//! login prompt to show and keys to take meanwhile.

const std = @import("std");
const builtin = @import("builtin");
const sys = @import("sys.zig");
const vt = @import("vt.zig");
const imgdecode = @import("imgdecode.zig");
const render = @import("render.zig");

const linux = std.os.linux;

/// The largest file read.
const file_max = 32 << 20;

pub const Job = struct {
    path: []const u8,
    /// Who reads the file: 0, or the user who named it.
    uid: u32 = 0,
    gid: u32 = 0,
    home: []const u8 = "",
    width: u32,
    height: u32,
    color: u32,
    opacity: u32,
};

/// What the child leaves ahead of the pixels, in memory the two share.
const Header = extern struct { done: u32, ok: u32, why: [64]u8 };
const pixels_at = 128;

/// Tests: the child stops, as a read on a disk that does not answer would.
pub var stall_for_test = false;

pub const Loader = struct {
    /// Readable (at its end) once the child is done; -1 while there is none.
    fd: i32 = -1,
    pid: i32 = 0,
    map: []align(8) u8 = &.{},
    /// The background colour the picture is faded into.
    color: u32 = 0,

    pub fn busy(self: *const Loader) bool {
        return self.fd >= 0;
    }

    pub fn start(self: *Loader, gpa: std.mem.Allocator, job: Job) !void {
        self.cancel();
        const len = pixels_at + @as(usize, job.width) * job.height * 4;
        const m = linux.mmap(null, len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED, .ANONYMOUS = true }, -1, 0);
        if (linux.errno(m) != .SUCCESS) return error.OutOfMemory;
        const base: [*]align(8) u8 = @ptrFromInt(m);
        errdefer _ = linux.munmap(base, len);

        var ends: [2]i32 = undefined;
        if (linux.errno(linux.pipe2(&ends, .{ .CLOEXEC = true })) != .SUCCESS) return error.NoPipe;
        // libc's fork, so that musl learns the child's thread id.
        const forked = std.c.fork();
        if (forked < 0) {
            _ = sys.close(ends[0]);
            _ = sys.close(ends[1]);
            return error.NoChild;
        }
        if (forked == 0) {
            vt.forgetTaken();
            _ = sys.close(ends[0]);
            work(gpa, job, base[0..len]);
            linux.exit_group(0);
        }
        _ = sys.close(ends[1]);
        self.* = .{ .fd = ends[0], .pid = @intCast(forked), .map = base[0..len], .color = job.color };
    }

    /// Whether the child is done, waiting up to `ms` for it.
    pub fn wait(self: *const Loader, ms: i64) bool {
        if (!self.busy()) return false;
        const until = nowMs() + ms;
        while (true) {
            var fds = [1]linux.pollfd{.{ .fd = self.fd, .events = linux.POLL.IN, .revents = 0 }};
            const left: i32 = @intCast(std.math.clamp(until - nowMs(), 0, std.math.maxInt(i32)));
            const rc = linux.poll(&fds, 1, left);
            switch (linux.errno(rc)) {
                .SUCCESS => return rc > 0,
                .INTR => {},
                else => return false,
            }
        }
    }

    /// The finished picture, the caller's to free. `why` is filled in when there is none.
    pub fn take(self: *Loader, gpa: std.mem.Allocator, why: *[64]u8) error{ NotUsed, OutOfMemory }![]u32 {
        std.debug.assert(self.busy());
        defer self.cancel();
        const header: *const Header = @ptrCast(self.map.ptr);
        if (header.done == 0) {
            why.* = @splat(0);
            @memcpy(why[0..12], "ReaderKilled");
            return error.NotUsed;
        }
        if (header.ok == 0) {
            why.* = header.why;
            return error.NotUsed;
        }
        const pixels: []const u32 = @ptrCast(@alignCast(self.map[pixels_at..]));
        return gpa.dupe(u32, pixels);
    }

    /// Ends the child, if there is one, and forgets what it was making.
    pub fn cancel(self: *Loader) void {
        if (!self.busy()) return;
        _ = sys.close(self.fd);
        _ = linux.kill(self.pid, .KILL);
        var status: i32 = 0;
        // Not waited for without end: a child deep in a hung mount may not die at once.
        for (0..100) |_| {
            if (linux.waitpid(self.pid, &status, linux.W.NOHANG) != 0) break;
            _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 1_000_000 }, null);
        }
        _ = linux.munmap(self.map.ptr, self.map.len);
        self.* = .{};
    }
};

/// In the child.
fn work(gpa: std.mem.Allocator, job: Job, map: []align(8) u8) void {
    const header: *Header = @ptrCast(map.ptr);
    if (builtin.is_test and stall_for_test) while (true) {
        _ = linux.pause();
    };
    const pixels: []u32 = @ptrCast(@alignCast(map[pixels_at..]));
    if (make(gpa, job, pixels)) {
        header.ok = 1;
    } else |e| {
        const name = @errorName(e);
        const n = @min(name.len, header.why.len - 1);
        @memcpy(header.why[0..n], name[0..n]);
    }
    header.done = 1;
}

fn make(gpa: std.mem.Allocator, job: Job, pixels: []u32) !void {
    // A picture the user named is read with their rights, not root's.
    if (job.uid != 0 and !sys.readOnlyAs(job.uid, job.gid)) return error.AccessDenied;
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const full = if (job.home.len > 0 and std.mem.startsWith(u8, job.path, "~/")) try std.fmt.bufPrint(&pb, "{s}/{s}", .{ job.home, job.path[2..] }) else job.path;
    // A name written into the file with the shell's backslashes is understood as well.
    var plain: [std.fs.max_path_bytes]u8 = undefined;
    const bytes = sys.readFile(gpa, full, file_max) catch |e| switch (e) {
        error.NotFound => try sys.readFile(gpa, @import("config.zig").unshell(&plain, full), file_max),
        else => return e,
    };
    defer gpa.free(bytes);
    const img = try imgdecode.decodeConfigured(gpa, bytes);
    defer img.deinit(gpa);
    render.coverBackdrop(pixels, job.width, job.height, img.rgba, img.width, img.height, job.color, job.opacity);
}

fn nowMs() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}
