// SPDX-License-Identifier: GPL-2.0-or-later
//! The few libc calls the console uses directly (SPEC.md 5.11). The console
//! talks to the kernel through file descriptors and ioctls; going through libc
//! (which Zig's standard library does too) keeps this file short and the same
//! for glibc and musl.

const std = @import("std");
const builtin = @import("builtin");

pub extern fn open(path: [*:0]const u8, flags: c_int, ...) c_int;
pub extern fn close(fd: c_int) c_int;
pub extern fn read(fd: c_int, buf: [*]u8, count: usize) isize;
pub extern fn write(fd: c_int, buf: [*]const u8, count: usize) isize;
pub extern fn ioctl(fd: c_int, request: c_ulong, ...) c_int;
pub extern fn rename(old: [*:0]const u8, new: [*:0]const u8) c_int;
pub extern fn unlink(path: [*:0]const u8) c_int;
pub extern fn mkdir(path: [*:0]const u8, mode: c_uint) c_int;
pub extern fn getenv(name: [*:0]const u8) ?[*:0]const u8;
pub extern fn geteuid() c_uint;
pub extern fn access(path: [*:0]const u8, mode: c_int) c_int;
pub extern fn __errno_location() *c_int;

pub const O_RDONLY = 0;
pub const O_WRONLY = 1;
pub const O_RDWR = 2;
pub const O_CREAT = 0o100;
pub const O_APPEND = 0o2000;
pub const O_TRUNC = 0o1000;
pub const O_NONBLOCK = 0o4000;
/// Without it a session leader that opens a terminal takes it as its own, and its owner can then signal us.
pub const O_NOCTTY = 0o400;
pub const O_CLOEXEC = 0o2000000;
pub const O_DIRECTORY = 0o200000;
pub const EINTR = 4;
pub const EAGAIN = 11;
pub const EACCES = 13;

pub fn errno() c_int {
    return __errno_location().*;
}

/// A path as a null-terminated string on the stack.
pub fn pathZ(buf: *[std.fs.max_path_bytes]u8, path: []const u8) ?[:0]const u8 {
    if (path.len >= buf.len) return null;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    return buf[0..path.len :0];
}

pub fn exists(path: []const u8) bool {
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const z = pathZ(&b, path) orelse return false;
    // With the rights in force (a user's, under `enterFsUser`), which plain access() ignores.
    // 0x200 is AT_EACCESS.
    return std.c.faccessat(std.c.AT.FDCWD, z.ptr, 0, 0x200) == 0;
}

pub fn env(name: [:0]const u8) ?[]const u8 {
    const v = getenv(name.ptr) orelse return null;
    return std.mem.span(v);
}

pub const ReadError = error{ NotFound, AccessDenied, TooBig, Failed, OutOfMemory };

/// Whole file into memory. A missing file is `error.NotFound`.
pub fn readFile(allocator: std.mem.Allocator, path: []const u8, max: usize) ReadError![]u8 {
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const z = pathZ(&b, path) orelse return error.Failed;
    // O_NONBLOCK, and only a regular file: opening a FIFO a user left in the way would otherwise
    // hold the whole console until something wrote to it.
    const fd = open(z.ptr, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOCTTY);
    if (fd < 0) return switch (errno()) {
        2 => error.NotFound,
        EACCES => error.AccessDenied,
        else => error.Failed,
    };
    defer _ = close(fd);
    var st: std.os.linux.Statx = undefined;
    const rc = std.os.linux.statx(fd, "", std.os.linux.AT.EMPTY_PATH, .{ .TYPE = true }, &st);
    if (std.os.linux.errno(rc) != .SUCCESS or (st.mode & 0o170000) != 0o100000) return error.Failed;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = read(fd, &chunk, chunk.len);
        if (n < 0) {
            if (errno() == EINTR) continue;
            return error.Failed;
        }
        if (n == 0) break;
        if (out.items.len + @as(usize, @intCast(n)) > max) return error.TooBig;
        try out.appendSlice(allocator, chunk[0..@intCast(n)]);
    }
    return out.toOwnedSlice(allocator);
}

extern fn setfsuid(uid: c_uint) c_int;
extern fn getuid() c_uint;
extern fn getgid() c_uint;
extern fn setgroups(n: usize, list: ?[*]const c_uint) c_int;

/// Root's supplementary groups go: acting as a user would otherwise keep them. `login` sets the
/// user's own groups itself.
pub fn dropGroups() void {
    _ = setgroups(0, null);
}
extern fn setfsgid(gid: c_uint) c_int;

/// Like `readFile`, but opened with the file-system identity of `uid` and `gid`, so a user's file
/// is read with that user's rights and no more: root cannot be steered by a link to read what the
/// user could not. Only regular files are read; a pipe or a device is `error.Failed`.
pub fn readFileAs(allocator: std.mem.Allocator, uid: u32, gid: u32, path: []const u8, max: usize) ReadError![]u8 {
    if (uid == 0) return readFile(allocator, path, max);
    return readInChild(allocator, uid, gid, path, max, read_deadline_ms);
}

/// A file whose path is the administrator's, read by a child with this process's own rights and
/// given up on in time. The path may lead to a drive that hangs rather than fails (a network
/// mount, a stuck disk), and a plain read of it would hold the console, and with it every VT switch.
pub fn readFileGuarded(allocator: std.mem.Allocator, path: []const u8, max: usize) ReadError![]u8 {
    return readInChild(allocator, std.c.geteuid(), std.c.getegid(), path, max, read_deadline_ms);
}

/// Longest a user's file may take to read.
const read_deadline_ms = 3000;
/// Tests: the next child stops as a read on a hung mount would.
var stall_for_test = false;

/// A user chooses the file, and can make it one that never answers (their own FUSE mount, a hung
/// network home). So a child opens and reads it with their rights, and is given up on in time: the
/// console must go on answering VT switches. It sends a status byte, then the file.
fn readInChild(allocator: std.mem.Allocator, uid: u32, gid: u32, path: []const u8, max: usize, deadline_ms: i64) ReadError![]u8 {
    const linux = std.os.linux;
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const z = pathZ(&b, path) orelse return error.Failed;
    var ends: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&ends, .{ .CLOEXEC = true })) != .SUCCESS) return error.Failed;
    defer _ = close(ends[0]);
    // libc's fork, not the system call: musl must learn the child's thread id, or abort() there
    // signals the parent.
    const forked = std.c.fork();
    if (forked < 0) {
        _ = close(ends[1]);
        return error.Failed;
    }
    if (forked == 0) {
        @import("vt.zig").forgetTaken();
        if (builtin.is_test and stall_for_test) while (true) {
            _ = linux.pause();
        };
        sendFile(ends[1], uid, gid, z);
    }
    _ = close(ends[1]);
    const pid: i32 = @intCast(forked);
    var status: i32 = 0;
    var reaped = false;
    defer if (!reaped) {
        _ = linux.kill(pid, .KILL);
        // Not waited for without end: a child deep in a hung mount may not die at once.
        for (0..100) |_| {
            if (linux.waitpid(pid, &status, linux.W.NOHANG) != 0) break;
            _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 1_000_000 }, null);
        }
    };

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var chunk: [4096]u8 = undefined;
    const end = monotonicMs() + deadline_ms;
    while (true) {
        const left = end - monotonicMs();
        var fds = [1]linux.pollfd{.{ .fd = ends[0], .events = linux.POLL.IN, .revents = 0 }};
        if (left <= 0) return error.Failed;
        const ready = linux.poll(&fds, 1, @intCast(left));
        if (linux.errno(ready) == .INTR) continue;
        if (linux.errno(ready) != .SUCCESS or ready == 0) return error.Failed;
        const n = read(ends[0], &chunk, chunk.len);
        if (n < 0) {
            if (errno() == EINTR) continue;
            return error.Failed;
        }
        if (n == 0) break;
        if (out.items.len + @as(usize, @intCast(n)) > max + 1) return error.TooBig;
        try out.appendSlice(allocator, chunk[0..@intCast(n)]);
    }
    while (linux.errno(linux.waitpid(pid, &status, 0)) == .INTR) {}
    reaped = true;
    if (out.items.len == 0) return error.Failed;
    switch (out.items[0]) {
        'k' => if (status != 0) return error.Failed,
        'n' => return error.NotFound,
        'a' => return error.AccessDenied,
        else => return error.Failed,
    }
    _ = out.orderedRemove(0);
    return out.toOwnedSlice(allocator);
}

fn monotonicMs() i64 {
    var ts: std.c.timespec = undefined;
    _ = std.c.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, ts.sec) * 1000 + @divTrunc(@as(i64, ts.nsec), 1_000_000);
}

/// The child's side: only system calls, nothing that allocates or locks.
fn sendFile(out: i32, uid: u32, gid: u32, z: [:0]const u8) noreturn {
    const linux = std.os.linux;
    dropGroups();
    _ = setfsgid(gid);
    _ = setfsuid(uid);
    // setfsuid reports no failure: ask which id is in force.
    const took = setfsuid(std.math.maxInt(c_uint)) == @as(c_int, @bitCast(uid));
    // O_NONBLOCK so that a FIFO cannot hold it; the file type is checked below.
    const fd = if (took) open(z.ptr, O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOCTTY) else -1;
    if (fd < 0) {
        const why: []const u8 = if (!took) "f" else switch (errno()) {
            2 => "n",
            EACCES => "a",
            else => "f",
        };
        _ = write(out, why.ptr, 1);
        linux.exit_group(0);
    }
    var st: linux.Statx = undefined;
    const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true }, &st);
    if (linux.errno(rc) != .SUCCESS or (st.mode & 0o170000) != 0o100000) { // S_IFREG
        _ = write(out, "f", 1);
        linux.exit_group(0);
    }
    _ = write(out, "k", 1);
    var chunk: [4096]u8 = undefined;
    while (true) {
        const n = read(fd, &chunk, chunk.len);
        if (n < 0 and errno() == EINTR) continue;
        if (n <= 0) linux.exit_group(if (n == 0) 0 else 1);
        writeAllFd(out, chunk[0..@intCast(n)]) catch linux.exit_group(1);
    }
}

/// Leaves this process able to open only what `uid` may, for a child that reads a file they
/// named. False if it could not be done, and then nothing is to be read.
pub fn readOnlyAs(uid: u32, gid: u32) bool {
    dropGroups();
    _ = setfsgid(gid);
    _ = setfsuid(uid);
    // setfsuid reports no failure: ask which id is in force.
    return setfsuid(std.math.maxInt(c_uint)) == @as(c_int, @bitCast(uid));
}

/// The real user id of process `pid`, from /proc; null when it is gone or unreadable.
pub fn processUid(allocator: std.mem.Allocator, pid: c_int) ?u32 {
    var pb: [48]u8 = undefined;
    const path = std.fmt.bufPrint(&pb, "/proc/{d}/status", .{pid}) catch return null;
    const text = readFile(allocator, path, 16 << 10) catch return null;
    defer allocator.free(text);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "Uid:")) continue;
        var it = std.mem.tokenizeAny(u8, line[4..], " \t");
        return std.fmt.parseInt(u32, it.next() orelse return null, 10) catch null;
    }
    return null;
}

/// Whether `pid` was started as a login shell: its name begins with a dash, as `login` gives it.
pub fn isLoginShell(allocator: std.mem.Allocator, pid: c_int) bool {
    var pb: [48]u8 = undefined;
    const path = std.fmt.bufPrint(&pb, "/proc/{d}/cmdline", .{pid}) catch return false;
    const text = readFile(allocator, path, 64 << 10) catch return false;
    defer allocator.free(text);
    return text.len > 0 and text[0] == '-';
}

/// Who the shell that `login` (process `parent`) started belongs to; null when there is none yet.
/// A child that is not root's is the user's shell, whatever it calls itself. A root child is the
/// shell only if started as one, which a helper that login or PAM runs on the way is not.
pub fn shellChildUid(allocator: std.mem.Allocator, parent: c_int) ?u32 {
    return shellBelow(allocator, parent, 1);
}

/// Whether `pid` is `login` itself, which a wrapper set as `login-program` runs as its child.
fn isLogin(allocator: std.mem.Allocator, pid: c_int) bool {
    var pb: [48]u8 = undefined;
    const path = std.fmt.bufPrint(&pb, "/proc/{d}/cmdline", .{pid}) catch return false;
    const text = readFile(allocator, path, 64 << 10) catch return false;
    defer allocator.free(text);
    var args = std.mem.splitScalar(u8, text, 0);
    const name = std.fs.path.basename(args.first());
    if (std.mem.eql(u8, name, "login")) return true;
    return std.mem.eql(u8, name, "busybox") and std.mem.eql(u8, args.next() orelse "", "login");
}

fn shellBelow(allocator: std.mem.Allocator, parent: c_int, wrappers: u32) ?u32 {
    const proc = std.c.opendir("/proc") orelse return null;
    defer _ = std.c.closedir(proc);
    while (std.c.readdir(proc)) |entry| {
        const name = std.mem.sliceTo(&entry.name, 0);
        const pid = std.fmt.parseInt(c_int, name, 10) catch continue;
        var pb: [48]u8 = undefined;
        const path = std.fmt.bufPrint(&pb, "/proc/{d}/stat", .{pid}) catch continue;
        const text = readFile(allocator, path, 4096) catch continue;
        defer allocator.free(text);
        // "pid (name) state ppid ...": the name may hold spaces and brackets.
        const after = std.mem.lastIndexOfScalar(u8, text, ')') orelse continue;
        var it = std.mem.tokenizeScalar(u8, text[after + 1 ..], ' ');
        _ = it.next(); // state
        const ppid = std.fmt.parseInt(c_int, it.next() orelse continue, 10) catch continue;
        if (ppid != parent) continue;
        const uid = processUid(allocator, pid) orelse continue;
        if (uid != 0 or isLoginShell(allocator, pid)) return uid;
        // Only through `login`: below a shell is whatever its owner ran, `su` included.
        if (wrappers > 0 and isLogin(allocator, pid)) if (shellBelow(allocator, pid, wrappers - 1)) |below| return below;
    }
    return null;
}

/// A font file: as `readFile`, and a gzip-compressed one (`.psf.gz`, how distributions ship the
/// console fonts) is unpacked. `max` limits what is read and what it unpacks to.
pub fn readFontFile(allocator: std.mem.Allocator, path: []const u8, max: usize) ReadError![]u8 {
    return unpackFont(allocator, try readFile(allocator, path, max), max);
}

/// `readFontFile` for a path that may not answer: see `readFileGuarded`.
pub fn readFontFileGuarded(allocator: std.mem.Allocator, path: []const u8, max: usize) ReadError![]u8 {
    return unpackFont(allocator, try readFileGuarded(allocator, path, max), max);
}

/// Takes `raw` over: as it is, or what it unpacks to.
pub fn unpackFont(allocator: std.mem.Allocator, raw: []u8, max: usize) ReadError![]u8 {
    if (raw.len < 2 or raw[0] != 0x1f or raw[1] != 0x8b) return raw;
    defer allocator.free(raw);
    return gunzip(allocator, raw, max);
}

pub fn gunzip(allocator: std.mem.Allocator, data: []const u8, max: usize) ReadError![]u8 {
    var in: std.Io.Reader = .fixed(data);
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    var d: std.compress.flate.Decompress = .init(&in, .gzip, &window);
    return d.reader.allocRemaining(allocator, .limited(max)) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.StreamTooLong => error.TooBig,
        else => error.Failed,
    };
}

/// Files opened from here on are checked against `uid`/`gid` instead of root's. Undo with `leaveFsUser`.
pub const FsUser = struct { uid: c_int, gid: c_int };

pub fn enterFsUser(uid: u32, gid: u32) FsUser {
    return .{ .gid = setfsgid(gid), .uid = setfsuid(uid) };
}

pub fn leaveFsUser(saved: FsUser) void {
    _ = setfsuid(@intCast(saved.uid));
    _ = setfsgid(@intCast(saved.gid));
}

pub const WriteError = error{ AccessDenied, Failed };

pub fn writeAllFd(fd: c_int, data: []const u8) !void {
    var rest = data;
    while (rest.len > 0) {
        const n = write(fd, rest.ptr, rest.len);
        if (n < 0) {
            if (errno() == EINTR) continue;
            return error.Failed;
        }
        rest = rest[@intCast(n)..];
    }
}

const O_NOFOLLOW = 0o400000;

/// Writes `data` to a new file `path`, readable by its owner only. Fails with `error.Exists`
/// when the name is taken (nothing is replaced) and never follows a symbolic link there.
pub fn writePrivateFile(path: []const u8, data: []const u8) error{ Exists, AccessDenied, Failed }!void {
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const z = pathZ(&pb, path) orelse return error.Failed;
    const fd = open(z.ptr, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, @as(c_uint, 0o600));
    if (fd < 0) {
        return switch (errno()) {
            17 => error.Exists,
            1, 13, 30 => error.AccessDenied,
            else => error.Failed,
        };
    }
    defer _ = close(fd);
    writeAllFd(fd, data) catch {
        _ = unlink(z.ptr);
        return error.Failed;
    };
}

extern fn readlink(path: [*:0]const u8, buf: [*]u8, size: usize) isize;
extern fn getpid() c_int;
extern fn fchmod(fd: c_int, mode: c_uint) c_int;
extern fn fchown(fd: c_int, owner: c_uint, group: c_uint) c_int;
extern fn fsync(fd: c_int) c_int;
extern fn flock(fd: c_int, operation: c_int) c_int;
const O_EXCL = 0o200;
const LOCK_EX = 2;
const LOCK_NB = 4;

/// The file `path` names, following symbolic links, so that writing replaces
/// the file a link points at and leaves the link.
fn followLinks(path: []const u8, out: *[std.fs.max_path_bytes]u8) ?[]const u8 {
    if (path.len >= out.len) return null;
    @memcpy(out[0..path.len], path);
    var len = path.len;
    for (0..16) |_| {
        var zb: [std.fs.max_path_bytes]u8 = undefined;
        const z = pathZ(&zb, out[0..len]) orelse return null;
        var target: [std.fs.max_path_bytes]u8 = undefined;
        const n = readlink(z.ptr, &target, target.len);
        if (n < 0) return out[0..len]; // not a link, or not there yet
        const t = target[0..@intCast(n)];
        // A relative target is relative to the link's directory.
        const keep = if (t.len > 0 and t[0] == '/') 0 else if (std.mem.lastIndexOfScalar(u8, out[0..len], '/')) |i| i + 1 else 0;
        if (keep + t.len >= out.len) return null;
        @memcpy(out[keep..][0..t.len], t);
        len = keep + t.len;
    }
    return null; // a loop of links
}

fn directoryOf(path: []const u8) []const u8 {
    const i = std.mem.lastIndexOfScalar(u8, path, '/') orelse return ".";
    return if (i == 0) "/" else path[0..i];
}

fn openDirectory(path: []const u8) c_int {
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const z = pathZ(&b, directoryOf(path)) orelse return -1;
    return open(z.ptr, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
}

/// Holds off others who read, change and write files in the directory of
/// `path`, until `close` on the descriptor. Null when it cannot be locked, as
/// when the directory cannot be opened; the write that follows will say why.
pub fn lockDirectoryOf(path: []const u8) ?c_int {
    const fd = openDirectory(path);
    if (fd < 0) return null;
    // Anyone who can read the directory can hold this lock: waited for, but not without end.
    for (0..500) |_| {
        if (flock(fd, LOCK_EX | LOCK_NB) == 0) return fd;
        if (errno() != EINTR and errno() != EAGAIN) break;
        _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 10_000_000 }, null);
    }
    _ = close(fd);
    return null;
}

fn writeError() WriteError {
    // EPERM, EACCES, EROFS
    return if (errno() == EACCES or errno() == 1 or errno() == 30) error.AccessDenied else error.Failed;
}

/// Write `data` to `path` through a temporary file and a rename, so a crash or
/// a full disk never leaves a half-written configuration. A file that is
/// replaced keeps its mode and owner; a new one is mode 0644 less the umask.
pub fn writeFileAtomic(path: []const u8, data: []const u8) WriteError!void {
    var rb: [std.fs.max_path_bytes]u8 = undefined;
    const target = followLinks(path, &rb) orelse return error.Failed;
    var b1: [std.fs.max_path_bytes]u8 = undefined;
    var b2: [std.fs.max_path_bytes]u8 = undefined;
    const final = pathZ(&b1, target) orelse return error.Failed;
    var tmp_name: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_path = std.fmt.bufPrint(&tmp_name, "{s}.{d}.tmp", .{ target, getpid() }) catch return error.Failed;
    const tmp = pathZ(&b2, tmp_path) orelse return error.Failed;

    const linux = std.os.linux;
    var old: linux.Statx = undefined;
    const exists_already = linux.errno(linux.statx(linux.AT.FDCWD, final.ptr, 0, .{ .MODE = true, .UID = true, .GID = true }, &old)) == .SUCCESS;

    // Only ever a file of our own making: O_EXCL refuses one that is there,
    // a symbolic link included. One left by a crashed run goes first.
    _ = unlink(tmp.ptr);
    const fd = open(tmp.ptr, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, @as(c_uint, 0o644));
    if (fd < 0) return writeError();
    var ok = false;
    defer if (!ok) {
        _ = unlink(tmp.ptr);
    };
    {
        defer if (!ok) {
            _ = close(fd);
        };
        writeAllFd(fd, data) catch return error.Failed;
        if (exists_already) {
            // Only root can give a file away; anyone else owns what they replace.
            _ = fchown(fd, old.uid, old.gid);
            if (fchmod(fd, old.mode & 0o7777) != 0) return writeError();
        }
        // The data must be on disk before the name points at it.
        if (fsync(fd) != 0) return error.Failed;
        ok = true;
    }
    ok = false;
    if (close(fd) != 0) return error.Failed;
    if (rename(tmp.ptr, final.ptr) != 0) return writeError();
    ok = true;
    const dir = openDirectory(target);
    if (dir >= 0) {
        _ = fsync(dir);
        _ = close(dir);
    }
}

pub fn makeDir(path: []const u8) void {
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const z = pathZ(&b, path) orelse return;
    _ = mkdir(z.ptr, 0o755);
}

/// A directory only its owner can look into: the console's runtime state and
/// logs (SPECS 16.2). One made with a wider mode is narrowed.
pub fn makePrivateDir(path: []const u8) void {
    var b: [std.fs.max_path_bytes]u8 = undefined;
    const z = pathZ(&b, path) orelse return;
    _ = mkdir(z.ptr, 0o700);
    const fd = open(z.ptr, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (fd < 0) return;
    _ = fchmod(fd, 0o700);
    _ = close(fd);
}

/// Print to standard output or error. Failures are ignored: there is nowhere
/// left to report them.
pub fn print(fd: c_int, comptime fmt: []const u8, args: anytype) void {
    var buf: [2048]u8 = undefined;
    const s = std.fmt.bufPrint(&buf, fmt, args) catch {
        // A long value, or a log tail in a report: all of it is printed.
        const long = std.fmt.allocPrint(std.heap.page_allocator, fmt, args) catch return;
        defer std.heap.page_allocator.free(long);
        writeAllFd(fd, long) catch {};
        return;
    };
    writeAllFd(fd, s) catch {};
}

// ---- logging -----------------------------------------------------------------

/// The runtime level; `[console] log-level` sets it, live. Messages go to
/// standard error, which the init system collects (dinit's log, the journal).
pub var log_level: std.log.Level = .info;
/// The VT this process is on, shown in every line; 0 for the config tool.
pub var log_vt: u32 = 0;

const Timespec = extern struct { sec: c_long, nsec: c_long };
extern fn clock_gettime(clock: c_int, ts: *Timespec) c_int;

/// A copy of every log line goes to a file under /run, so a report can include
/// what the console said even when the init system's log is out of reach.
var log_fd: c_int = -1;
var log_bytes: usize = 0;
const log_cap = 1 << 20;
var log_path_buf: [96]u8 = undefined;
var log_path_len: usize = 0;
/// The log a screen process joined (`joinLogFile`): the console that owns it rotates it, so this is
/// opened again when this screen has written a log's worth, to follow it to the new file.
var join_path_buf: [96]u8 = undefined;
var join_path_len: usize = 0;

/// Start `<dir>/tty<vt>.log`, keeping the previous one as `.log.1`.
pub fn openLogFile(dir: []const u8, vt: u32) void {
    makePrivateDir(dir);
    const path = std.fmt.bufPrint(&log_path_buf, "{s}/tty{d}.log", .{ dir, vt }) catch return;
    log_path_len = path.len;
    startLogFile();
}

/// Adds to the VT's log, which the console on the VT owns and rotates: for its other screens.
pub fn joinLogFile(dir: []const u8, vt: u32) void {
    var buf: [96]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "{s}/tty{d}.log", .{ dir, vt }) catch return;
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const pz = pathZ(&pb, path) orelse return;
    log_path_len = 0;
    @memcpy(join_path_buf[0..path.len], path);
    join_path_len = path.len;
    log_fd = open(pz.ptr, O_WRONLY | O_APPEND | O_CLOEXEC);
    log_bytes = 0;
}

/// A joined log whose owner has rotated it (the path now names another file than the one open): open
/// the path again, for the new file. False: it is still the same file.
fn rejoinLogFile() bool {
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const pz = pathZ(&pb, join_path_buf[0..join_path_len]) orelse return false;
    const linux = std.os.linux;
    var open_st: linux.Statx = undefined;
    var path_st: linux.Statx = undefined;
    if (linux.errno(linux.statx(log_fd, "", linux.AT.EMPTY_PATH, .{ .INO = true }, &open_st)) != .SUCCESS) return false;
    if (linux.errno(linux.statx(linux.AT.FDCWD, pz.ptr, 0, .{ .INO = true }, &path_st)) != .SUCCESS) return false;
    if (open_st.ino == path_st.ino and open_st.dev_major == path_st.dev_major and open_st.dev_minor == path_st.dev_minor) return false;
    const fresh = open(pz.ptr, O_WRONLY | O_APPEND | O_CLOEXEC);
    if (fresh < 0) return false; // keep writing to the one there is
    _ = close(log_fd);
    log_fd = fresh;
    log_bytes = 0;
    return true;
}

/// A new, empty log; the one in use, or left by the last run, becomes `.log.1`.
fn startLogFile() void {
    const path = log_path_buf[0..log_path_len];
    var ob: [100]u8 = undefined;
    const old = std.fmt.bufPrint(&ob, "{s}.1", .{path}) catch return;
    var b1: [std.fs.max_path_bytes]u8 = undefined;
    var b2: [std.fs.max_path_bytes]u8 = undefined;
    const pz = pathZ(&b1, path) orelse return;
    const oz = pathZ(&b2, old) orelse return;
    if (log_fd >= 0) _ = close(log_fd);
    _ = rename(pz.ptr, oz.ptr);
    log_fd = open(pz.ptr, O_WRONLY | O_CREAT | O_TRUNC | O_APPEND | O_CLOEXEC, @as(c_uint, 0o600));
    log_bytes = 0;
}

/// A full log starts over, so the newest lines, the ones that explain a
/// failure, are always kept.
fn appendToLog(line: []const u8) void {
    // A joined log is not ours to rotate: its owner does, and this follows it to the new file.
    if (log_fd >= 0 and log_path_len == 0 and join_path_len > 0) _ = rejoinLogFile();
    if (log_fd >= 0 and log_bytes + line.len > log_cap) {
        if (log_path_len == 0) return; // a joined log that is still full: not ours to fill
        // A line logged while acting as a user must not rotate the log with that user's rights:
        // it is in root's directory, and the log would be lost.
        const saved = enterFsUser(getuid(), getgid());
        defer leaveFsUser(saved);
        startLogFile();
    }
    if (log_fd < 0) return;
    writeAllFd(log_fd, line) catch {};
    log_bytes += line.len;
}

pub fn parseLevel(text: []const u8) std.log.Level {
    if (std.mem.eql(u8, text, "error")) return .err;
    if (std.mem.eql(u8, text, "warn")) return .warn;
    if (std.mem.eql(u8, text, "debug")) return .debug;
    return .info;
}

/// Replaces control characters: a settings value or file name can hold them, and in a log they forge
/// lines and drive the terminal that shows it. Tabs stay, and newlines if asked.
pub fn scrub(text: []u8, keep_newlines: bool) void {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const ch = text[i];
        if (ch == '\t' or (ch == '\n' and keep_newlines)) continue;
        if (ch < 0x20 or ch == 0x7f) text[i] = '?';
        // U+0080 to U+009F, the 8-bit controls, as UTF-8.
        if (ch == 0xC2 and i + 1 < text.len and text[i + 1] >= 0x80 and text[i + 1] <= 0x9F) {
            text[i] = '?';
            text[i + 1] = '?';
        }
    }
}

/// `std_options.logFn`: `dkconsole[tty1] [   12.345] info(drm): message`.
/// The time is seconds since boot, as in dmesg, so lines can be lined up with
/// the kernel's.
pub fn logFn(
    comptime level: std.log.Level,
    comptime scope: @EnumLiteral(),
    comptime fmt: []const u8,
    args: anytype,
) void {
    if (@backingInt(level) > @backingInt(log_level)) return;
    var buf: [1024]u8 = undefined;
    var ts: Timespec = undefined;
    _ = clock_gettime(7, &ts); // CLOCK_BOOTTIME
    var w: std.Io.Writer = .fixed(&buf);
    w.print("dkconsole", .{}) catch {};
    if (log_vt != 0) w.print("[tty{d}]", .{log_vt}) catch {};
    w.print(" [{d:>6}.{d:0>3}] {s}", .{ @as(u64, @intCast(ts.sec)), @as(u64, @intCast(@divTrunc(ts.nsec, 1_000_000))), @tagName(level) }) catch {};
    if (scope != .default) w.print("({s})", .{@tagName(scope)}) catch {};
    w.print(": " ++ fmt ++ "\n", args) catch {};
    const line = w.buffered();
    scrub(line[0 .. line.len - @intFromBool(std.mem.endsWith(u8, line, "\n"))], false);
    writeAllFd(2, line) catch {};
    appendToLog(line);
}

const testing = std.testing;
extern fn symlink(target: [*:0]const u8, link: [*:0]const u8) c_int;
extern fn chmod(path: [*:0]const u8, mode: c_uint) c_int;

/// A name under /tmp that no other run of the tests has.
pub fn testPath(buf: []u8, name: []const u8) [:0]const u8 {
    return std.fmt.bufPrintSentinel(buf, "/tmp/dkconsole-{d}-{s}", .{ getpid(), name }, 0) catch unreachable;
}

pub fn modeOf(path: [*:0]const u8, follow: bool) u16 {
    const linux = std.os.linux;
    var st: linux.Statx = undefined;
    _ = linux.statx(linux.AT.FDCWD, path, if (follow) 0 else linux.AT.SYMLINK_NOFOLLOW, .{ .MODE = true, .TYPE = true }, &st);
    return st.mode;
}

test "writing a file keeps its mode and the link that names it" {
    var nb: [64]u8 = undefined;
    const root = try std.fmt.bufPrintSentinel(&nb, "/tmp/dkconsole-write-{d}", .{getpid()}, 0);
    makeDir(root);
    var rb: [96]u8 = undefined;
    var lb: [96]u8 = undefined;
    const real = try std.fmt.bufPrintSentinel(&rb, "{s}/real.toml", .{root}, 0);
    const link = try std.fmt.bufPrintSentinel(&lb, "{s}/config.toml", .{root}, 0);
    defer {
        _ = unlink(link.ptr);
        _ = unlink(real.ptr);
        _ = std.os.linux.rmdir(root.ptr);
    }
    try writeFileAtomic(real, "one");
    try testing.expectEqual(@as(c_int, 0), chmod(real.ptr, 0o600));
    try testing.expectEqual(@as(c_int, 0), symlink("real.toml", link.ptr));

    const lock = lockDirectoryOf(link).?;
    defer _ = close(lock);
    try writeFileAtomic(link, "two");

    try testing.expectEqual(@as(u16, std.os.linux.S.IFLNK), modeOf(link.ptr, false) & std.os.linux.S.IFMT);
    try testing.expectEqual(@as(u16, 0o600), modeOf(real.ptr, true) & 0o7777);
    const text = try readFile(testing.allocator, real, 16);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("two", text);
}

test "the runtime directory is private, also if it was not" {
    var nb: [64]u8 = undefined;
    const dir = try std.fmt.bufPrintSentinel(&nb, "/tmp/dkconsole-private-{d}", .{getpid()}, 0);
    makeDir(dir);
    defer _ = std.os.linux.rmdir(dir.ptr);
    makePrivateDir(dir);
    try testing.expectEqual(@as(u16, 0o700), modeOf(dir.ptr, true) & 0o7777);
}

test "a full log starts over and keeps the newest lines" {
    var nb: [64]u8 = undefined;
    const dir = try std.fmt.bufPrintSentinel(&nb, "/tmp/dkconsole-log-{d}", .{getpid()}, 0);
    openLogFile(dir, 1);
    defer {
        _ = close(log_fd);
        log_fd = -1;
        var pb: [96]u8 = undefined;
        for ([_][]const u8{ "tty1.log", "tty1.log.1" }) |name| {
            const p = std.fmt.bufPrintSentinel(&pb, "{s}/{s}", .{ dir, name }, 0) catch unreachable;
            _ = unlink(p.ptr);
        }
        _ = std.os.linux.rmdir(dir.ptr);
    }
    const filler: [4096]u8 = @splat('x');
    for (0..log_cap / filler.len + 1) |_| appendToLog(&filler);
    appendToLog("the newest line\n");
    var pb: [96]u8 = undefined;
    const now = try readFile(testing.allocator, try std.fmt.bufPrint(&pb, "{s}/tty1.log", .{dir}), log_cap);
    defer testing.allocator.free(now);
    try testing.expect(std.mem.endsWith(u8, now, "the newest line\n"));
    const before = try readFile(testing.allocator, try std.fmt.bufPrint(&pb, "{s}/tty1.log.1", .{dir}), log_cap);
    testing.allocator.free(before);
}

test "a screen that joined a log follows the owner's rotation, and does not fill a full one" {
    var dirbuf: [64]u8 = undefined;
    const dir = try std.fmt.bufPrintSentinel(&dirbuf, "/tmp/dkconsole-join-test-{d}", .{std.os.linux.getpid()}, 0);
    makePrivateDir(dir);
    // The owner starts the log; this process then joins it, as a screen does.
    openLogFile(dir, 1);
    _ = close(log_fd);
    log_fd = -1;
    joinLogFile(dir, 1);
    defer {
        _ = close(log_fd);
        log_fd = -1;
        join_path_len = 0;
        var pb: [96]u8 = undefined;
        for ([_][]const u8{ "tty1.log", "tty1.log.1" }) |name| {
            const p = std.fmt.bufPrintSentinel(&pb, "{s}/{s}", .{ dir, name }, 0) catch unreachable;
            _ = unlink(p.ptr);
        }
        _ = std.os.linux.rmdir(dir.ptr);
    }
    const filler: [4096]u8 = @splat('x');
    for (0..log_cap / filler.len + 1) |_| appendToLog(&filler);
    // The owner rotates: the old file is renamed and a new one made.
    var b1: [96]u8 = undefined;
    var b2: [96]u8 = undefined;
    const cur = try std.fmt.bufPrintSentinel(&b1, "{s}/tty1.log", .{dir}, 0);
    const old = try std.fmt.bufPrintSentinel(&b2, "{s}/tty1.log.1", .{dir}, 0);
    _ = rename(cur.ptr, old.ptr);
    const made = open(cur.ptr, O_WRONLY | O_CREAT | O_TRUNC | O_APPEND | O_CLOEXEC, @as(c_uint, 0o600));
    try testing.expect(made >= 0);
    _ = close(made);
    // The next lines (a line that would go over the cap makes it look again) land in the new file.
    for (0..4) |_| appendToLog(&filler);
    appendToLog("after the rotation\n");
    const now = try readFile(testing.allocator, cur[0..cur.len], log_cap);
    defer testing.allocator.free(now);
    try testing.expect(std.mem.endsWith(u8, now, "after the rotation\n"));
}

test "a gzip-compressed font file is unpacked, and a limit is kept" {
    const gz = [_]u8{ 0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0xff, 0xcb, 0x48, 0xcd, 0xc9, 0xc9, 0x57, 0x48, 0xcb, 0xcf, 0x2b, 0xe1, 0x02, 0x00, 0xa5, 0x21, 0xe7, 0x6d, 0x0b, 0x00, 0x00, 0x00 };
    const out = try gunzip(std.testing.allocator, &gz, 1024);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings("hello font\n", out);
    try std.testing.expectError(error.TooBig, gunzip(std.testing.allocator, &gz, 4));
    try std.testing.expectError(error.Failed, gunzip(std.testing.allocator, "\x1f\x8bnot gzip", 1024));
}

extern fn mkfifo(path: [*:0]const u8, mode: c_uint) c_int;

test "a FIFO in the place of a file is refused at once, not waited on" {
    var path_name: [96]u8 = undefined;
    const path = testPath(&path_name, "fifo-test");
    var pb: [std.fs.max_path_bytes]u8 = undefined;
    const z = pathZ(&pb, path).?;
    _ = unlink(z.ptr);
    try std.testing.expectEqual(@as(c_int, 0), mkfifo(z.ptr, 0o600));
    defer _ = unlink(z.ptr);
    try std.testing.expectError(error.Failed, readFile(std.testing.allocator, path, 1024));
    try std.testing.expectError(error.Failed, readFontFile(std.testing.allocator, path, 1024));
    // Ordinary files, and the files of /proc, still read.
    const v = try readFile(std.testing.allocator, "/proc/version", 4096);
    std.testing.allocator.free(v);
}

extern "c" fn posix_openpt(flags: c_int) c_int;
extern "c" fn grantpt(fd: c_int) c_int;
extern "c" fn unlockpt(fd: c_int) c_int;
extern "c" fn ptsname_r(fd: c_int, buf: [*]u8, len: usize) c_int;
extern "c" fn setsid() c_int;

test "reading a file that is a terminal does not make it the process's controlling terminal" {
    const linux = std.os.linux;
    const master = posix_openpt(O_RDWR | O_NOCTTY);
    try std.testing.expect(master >= 0);
    defer _ = close(master);
    _ = grantpt(master);
    _ = unlockpt(master);
    var name: [64]u8 = @splat(0);
    try std.testing.expectEqual(@as(c_int, 0), ptsname_r(master, &name, name.len));
    const slave = std.mem.sliceTo(&name, 0);
    const uid = std.c.getuid();
    const gid = std.c.getgid();
    const pid = linux.fork();
    if (pid == 0) {
        // As a service starts: a session leader with no controlling terminal.
        _ = setsid();
        if (readFile(std.heap.page_allocator, slave, 16)) |_| {} else |_| {}
        if (readFileAs(std.heap.page_allocator, uid, gid, slave, 16)) |_| {} else |_| {}
        linux.exit_group(if (open("/dev/tty", O_RDWR) >= 0) 1 else 0);
    }
    var status: i32 = 0;
    _ = linux.waitpid(@intCast(pid), &status, 0);
    try std.testing.expectEqual(@as(i32, 0), status);
}

test "text from a setting cannot forge a line or drive the terminal that shows the log" {
    var text = "a\x1b]52;c;x\x07\nforged\tkeep \xc2\x9b2J \xc3\xa9".*;
    scrub(&text, false);
    try std.testing.expectEqualStrings("a?]52;c;x??forged\tkeep ??2J \xc3\xa9", &text);
    var lines = "one\ntwo\x1b".*;
    scrub(&lines, true);
    try std.testing.expectEqualStrings("one\ntwo?", &lines);
}

test "a user's file that never answers is given up on" {
    if (getuid() == 0) return error.SkipZigTest;
    stall_for_test = true;
    defer stall_for_test = false;
    const before = monotonicMs();
    try std.testing.expectError(error.Failed, readInChild(std.testing.allocator, getuid(), getgid(), "/etc/hostname", 64, 200));
    try std.testing.expect(monotonicMs() - before < 2000);
}

test "a file read through the guard is the same file, and a missing one is not found" {
    const a = std.testing.allocator;
    const v = try readFileGuarded(a, "/proc/version", 4096);
    a.free(v);
    try std.testing.expectError(error.NotFound, readFileGuarded(a, "/nonexistent/dkconsole-font.ttf", 4096));
}

test "as root: a file only root may read is refused to a user" {
    if (std.c.geteuid() != 0) return error.SkipZigTest;
    var nb: [64]u8 = undefined;
    const path = testPath(&nb, "root-only");
    defer _ = unlink(path.ptr);
    try writePrivateFile(path, "secret");
    try testing.expectError(error.AccessDenied, readFileAs(testing.allocator, 65534, 65534, path, 64));
}
