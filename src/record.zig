// SPDX-License-Identifier: GPL-2.0-or-later
//! Screen recording through ffmpeg, when it is installed. The console writes raw frames to
//! ffmpeg's input; ffmpeg encodes them into a Matroska file, stamping each with the time it
//! arrived, so a still screen costs a frame a second and a busy one up to ten.
//!
//! ffmpeg runs with the logged-in user's rights and nothing of the console's but its input.
//! Nothing here waits for it: a slow or stopped ffmpeg drops frames, never the console.

const std = @import("std");
const builtin = @import("builtin");
const sys = @import("sys.zig");

const linux = std.os.linux;
const log = std.log.scoped(.record);

/// The shortest time between two frames, and the longest while nothing changes.
pub const frame_ms = 100;
pub const idle_frame_ms = 1000;

/// Fixed places: the console is root, and PATH is not to be trusted with that.
const ffmpeg_paths = [_][:0]const u8{ "/usr/bin/ffmpeg", "/usr/local/bin/ffmpeg", "/bin/ffmpeg" };

extern fn access(path: [*:0]const u8, mode: c_int) c_int;

/// The ffmpeg to use, or null where there is none.
pub fn find() ?[:0]const u8 {
    for (ffmpeg_paths) |p| if (access(p.ptr, 1) == 0) return p; // X_OK
    return null;
}

pub const Options = struct {
    ffmpeg: [:0]const u8,
    /// An absolute path that does not exist yet.
    out: [:0]const u8,
    width: u32,
    height: u32,
    uid: u32,
    gid: u32,
    /// Sound to record with the picture; none by default.
    audio: ?Audio = null,
    /// The group that may open sound devices, when the user is in it.
    audio_group: ?u32 = null,
};

pub const Audio = struct {
    /// ffmpeg's name for where the sound comes from.
    format: [:0]const u8,
    source: [:0]const u8,
};

var source_buf: [128]u8 = undefined;
var runtime_buf: [48]u8 = undefined;

/// What `record-audio` asks for: nothing when empty, else that source through the user's sound
/// server, or ALSA where they run none.
pub fn audioFor(setting: []const u8, uid: u32) ?Audio {
    if (setting.len == 0) return null;
    const source = std.fmt.bufPrintSentinel(&source_buf, "{s}", .{setting}, 0) catch return null;
    var pb: [64]u8 = undefined;
    const socket = std.fmt.bufPrint(&pb, "/run/user/{d}/pulse/native", .{uid}) catch return null;
    return .{ .format = if (sys.exists(socket)) "pulse" else "alsa", .source = source };
}

const Group = extern struct { name: ?[*:0]u8, passwd: ?[*:0]u8, gid: u32, mem: ?*anyopaque };
extern fn getgrnam(name: [*:0]const u8) ?*Group;
extern fn getgrouplist(user: [*:0]const u8, group: u32, groups: [*]u32, count: *c_int) c_int;

/// The `audio` group's number, if `user` is in it.
pub fn audioGroup(user: ?[*:0]const u8, gid: u32) ?u32 {
    const name = user orelse return null;
    var groups: [64]u32 = undefined;
    var count: c_int = groups.len;
    if (getgrouplist(name, gid, &groups, &count) < 0) return null;
    const audio = (getgrnam("audio") orelse return null).gid;
    for (groups[0..@intCast(count)]) |g| if (g == audio) return audio;
    return null;
}

pub const Recorder = struct {
    /// The socket ffmpeg reads from; -1 while not recording.
    fd: i32 = -1,
    pid: i32 = -1,
    /// What ffmpeg says, kept in memory to log if it fails.
    messages: i32 = -1,
    width: u32 = 0,
    height: u32 = 0,
    /// One frame, 4 bytes a pixel, and how much of it has been sent.
    frame: []align(4096) u8 = &.{},
    sent: usize = 0,
    /// Sound is being recorded too.
    audio: bool = false,

    pub fn active(self: *const Recorder) bool {
        return self.fd >= 0;
    }

    /// Whether ffmpeg has gone while still being recorded to; it is left to be waited for.
    pub fn exited(self: *const Recorder) bool {
        if (self.fd < 0 or self.pid <= 0) return false;
        var path: [48]u8 = undefined;
        const z = std.fmt.bufPrintSentinel(&path, "/proc/{d}/stat", .{self.pid}, 0) catch return false;
        const fd = sys.open(z.ptr, 0, @as(c_uint, 0));
        if (fd < 0) return false;
        defer _ = sys.close(fd);
        var text: [512]u8 = undefined;
        const n = sys.read(fd, &text, text.len);
        if (n <= 0) return false;
        const after = std.mem.lastIndexOfScalar(u8, text[0..@intCast(n)], ')') orelse return false;
        return after + 2 < n and text[after + 2] == 'Z';
    }

    /// Part of a frame is still to be sent: poll `fd` for writing.
    pub fn pending(self: *const Recorder) bool {
        return self.fd >= 0 and self.sent < self.frame.len;
    }

    pub fn start(self: *Recorder, allocator: std.mem.Allocator, o: Options) error{Failed}!void {
        std.debug.assert(!self.active());
        const frame = allocator.alignedAlloc(u8, .fromByteUnits(4096), @as(usize, o.width) * o.height * 4) catch return error.Failed;
        errdefer allocator.free(frame);

        var size_buf: [32]u8 = undefined;
        const size = std.fmt.bufPrintSentinel(&size_buf, "{d}x{d}", .{ o.width, o.height }, 0) catch return error.Failed;
        var args: [48:null]?[*:0]const u8 = @splat(null);
        var n: usize = 0;
        const add = struct {
            fn add(list: *[48:null]?[*:0]const u8, at: *usize, more: []const [*:0]const u8) void {
                for (more) |m| {
                    list[at.*] = m;
                    at.* += 1;
                }
            }
        }.add;
        add(&args, &n, &.{ o.ffmpeg.ptr, "-hide_banner", "-nostdin", "-loglevel", "error", "-n" });
        add(&args, &n, &.{ "-f", "rawvideo", "-pixel_format", "bgr0", "-video_size", size.ptr, "-framerate", "10" });
        add(&args, &n, &.{ "-use_wallclock_as_timestamps", "1", "-i", "pipe:0" });
        if (o.audio) |sound| add(&args, &n, &.{ "-thread_queue_size", "1024", "-f", sound.format.ptr, "-i", sound.source.ptr });
        add(&args, &n, &.{ "-vf", "pad=ceil(iw/2)*2:ceil(ih/2)*2,format=yuv420p", "-preset", "veryfast", "-q:v", "4" });
        // The sound never ends by itself: the file ends with the picture.
        if (o.audio != null) add(&args, &n, &.{ "-c:a", "aac", "-shortest" });
        add(&args, &n, &.{ "-f", "matroska", o.out.ptr });
        // Where the user's sound server listens.
        const runtime = std.fmt.bufPrintSentinel(&runtime_buf, "XDG_RUNTIME_DIR=/run/user/{d}", .{o.uid}, 0) catch return error.Failed;
        const envp = [_:null]?[*:0]const u8{ "PATH=/usr/bin:/bin", "LANG=C", runtime.ptr };

        var ends: [2]i32 = undefined;
        if (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &ends)) != .SUCCESS) return error.Failed;
        errdefer _ = sys.close(ends[0]);
        defer _ = sys.close(ends[1]);
        const made = linux.memfd_create("ffmpeg-messages", linux.MFD.CLOEXEC);
        if (linux.errno(made) != .SUCCESS) return error.Failed;
        const messages: i32 = @intCast(made);
        errdefer _ = sys.close(messages);

        // libc's fork: see sys.zig.
        const forked = std.c.fork();
        if (forked < 0) return error.Failed;
        if (forked == 0) {
            @import("vt.zig").forgetTaken();
            becomeFfmpeg(o, ends[1], messages, &args, &envp);
        }
        self.* = .{ .fd = ends[0], .pid = @intCast(forked), .messages = messages, .width = o.width, .height = o.height, .frame = frame, .sent = frame.len, .audio = o.audio != null };
    }

    /// The child's side: only system calls, nothing that allocates or locks.
    fn becomeFfmpeg(o: Options, input: i32, messages: i32, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) noreturn {
        _ = linux.setsid();
        const null_fd = linux.open("/dev/null", .{ .ACCMODE = .WRONLY }, 0);
        if (linux.errno(null_fd) != .SUCCESS) linux.exit_group(126);
        if (linux.errno(linux.dup2(input, 0)) != .SUCCESS) linux.exit_group(126);
        if (linux.errno(linux.dup2(@intCast(null_fd), 1)) != .SUCCESS) linux.exit_group(126);
        if (linux.errno(linux.dup2(messages, 2)) != .SUCCESS) linux.exit_group(126);
        // The user can look into their own process: it gets none of the console's files.
        if (linux.errno(linux.syscall3(.close_range, 3, std.math.maxInt(u32), 0)) != .SUCCESS) linux.exit_group(126);
        if (linux.geteuid() == 0) {
            sys.dropGroups();
            if (o.audio_group) |g| {
                const only = [_]u32{g};
                if (linux.errno(linux.syscall2(.setgroups, 1, @intFromPtr(&only))) != .SUCCESS) linux.exit_group(126);
            }
            if (linux.errno(linux.setresgid(o.gid, o.gid, o.gid)) != .SUCCESS) linux.exit_group(126);
            if (linux.errno(linux.setresuid(o.uid, o.uid, o.uid)) != .SUCCESS) linux.exit_group(126);
        }
        if (linux.getuid() != o.uid or linux.geteuid() != o.uid) linux.exit_group(126);
        _ = linux.prctl(@backingInt(linux.PR.SET_NO_NEW_PRIVS), 1, 0, 0, 0);
        _ = linux.syscall3(.setpriority, 0, 0, 10); // behind whatever is being recorded
        _ = linux.syscall1(.umask, 0o077); // the video is its owner's alone
        _ = linux.chdir("/");
        _ = linux.execve(o.ffmpeg.ptr, argv, envp);
        linux.exit_group(127);
    }

    /// Hands `frame` to ffmpeg, as much as it takes now. False: it has gone.
    pub fn send(self: *Recorder) bool {
        while (self.sent < self.frame.len) {
            const rest = self.frame[self.sent..];
            const rc = linux.sendto(self.fd, rest.ptr, rest.len, linux.MSG.DONTWAIT | linux.MSG.NOSIGNAL, null, 0);
            switch (linux.errno(rc)) {
                .SUCCESS => self.sent += rc,
                .AGAIN => return true,
                .INTR => {},
                else => return false,
            }
        }
        return true;
    }

    /// What ffmpeg has said so far, for finding out why it went.
    pub fn said(self: *const Recorder, buf: []u8) []u8 {
        if (self.messages < 0) return buf[0..0];
        const n = linux.pread(self.messages, buf.ptr, buf.len, 0);
        return buf[0..if (linux.errno(n) == .SUCCESS) n else 0];
    }

    /// Ends ffmpeg's input, which makes it finish the file. Returns the process, to be reaped
    /// with `reap` once it has exited.
    pub fn stop(self: *Recorder, allocator: std.mem.Allocator) Ending {
        const ending: Ending = .{ .pid = self.pid, .messages = self.messages };
        _ = sys.close(self.fd);
        allocator.free(self.frame);
        self.* = .{};
        return ending;
    }
};

/// A short reason for a recording that ended, from what ffmpeg said; null when it is not recognised.
pub fn reason(said: []const u8) ?[]const u8 {
    const table = [_]struct { find: []const u8, why: []const u8 }{
        .{ .find = "No space left", .why = "recording failed: the disk is full" },
        .{ .find = "Disk quota", .why = "recording failed: over the disk quota" },
        .{ .find = "Permission denied", .why = "recording failed: no permission to write there (or to the sound device)" },
        .{ .find = "No such file or directory", .why = "recording failed: the video directory does not exist" },
        .{ .find = "Read-only file system", .why = "recording failed: the video directory is read-only" },
        .{ .find = "Connection refused", .why = "recording failed: the sound server is not running (see record-audio)" },
        .{ .find = "Device or resource busy", .why = "recording failed: the sound device is busy" },
        .{ .find = "Unknown input format", .why = "recording failed: ffmpeg has no support for the sound system (see record-audio)" },
    };
    for (table) |t| if (std.mem.indexOf(u8, said, t.find) != null) return t.why;
    return null;
}

/// An ffmpeg that is finishing its file.
pub const Ending = struct {
    pid: i32 = -1,
    messages: i32 = -1,

    /// True once it has exited (or there is none); a failure is logged with what it said.
    pub fn reap(self: *Ending) bool {
        if (self.pid <= 0) return true;
        var status: i32 = 0;
        const rc = linux.waitpid(self.pid, &status, linux.W.NOHANG);
        if (linux.errno(rc) == .SUCCESS and rc == 0) return false;
        if (linux.errno(rc) == .SUCCESS and status != 0) {
            var said: [400]u8 = undefined;
            const n = linux.pread(self.messages, &said, said.len, 0);
            const text = said[0..if (linux.errno(n) == .SUCCESS) n else 0];
            sys.scrub(text, false);
            log.warn("ffmpeg failed (status {d}): {s}", .{ status, text });
        }
        self.drop();
        return true;
    }

    /// Gives up on it: one that will not finish is killed.
    pub fn kill(self: *Ending) void {
        if (self.pid <= 0) return;
        _ = linux.kill(self.pid, .KILL);
        var status: i32 = 0;
        while (linux.errno(linux.waitpid(self.pid, &status, 0)) == .INTR) {}
        self.drop();
    }

    fn drop(self: *Ending) void {
        _ = sys.close(self.messages);
        self.* = .{};
    }
};

const testing = std.testing;

test "frames become a video file only its owner can read" {
    const ffmpeg = find() orelse return error.SkipZigTest;
    var path_buf: [64]u8 = undefined;
    const out = sys.testPath(&path_buf, "video.mkv");
    _ = std.c.unlink(out.ptr);
    defer _ = std.c.unlink(out.ptr);
    var r: Recorder = .{};
    try r.start(testing.allocator, .{ .ffmpeg = ffmpeg, .out = out, .width = 63, .height = 47, .uid = std.c.getuid(), .gid = std.c.getgid() });
    for (0..3) |i| {
        @memset(r.frame, @intCast(i * 80));
        r.sent = 0;
        while (r.pending()) {
            try testing.expect(r.send());
            _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 5_000_000 }, null);
        }
    }
    var ending = r.stop(testing.allocator);
    try testing.expect(!r.active());
    for (0..2000) |_| {
        if (ending.reap()) break;
        _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 5_000_000 }, null);
    }
    try testing.expectEqual(@as(i32, -1), ending.pid);
    const video = try sys.readFile(testing.allocator, out, 1 << 20);
    defer testing.allocator.free(video);
    try testing.expect(std.mem.startsWith(u8, video, "\x1a\x45\xdf\xa3")); // Matroska
    try testing.expectEqual(@as(u16, 0o600), sys.modeOf(out.ptr, true) & 0o777);
}

test "with sound, the file still ends when the picture does" {
    const ffmpeg = find() orelse return error.SkipZigTest;
    var path_buf: [64]u8 = undefined;
    const out = sys.testPath(&path_buf, "sound.mkv");
    _ = std.c.unlink(out.ptr);
    defer _ = std.c.unlink(out.ptr);
    var r: Recorder = .{};
    // A tone that never stops, as a microphone does not.
    try r.start(testing.allocator, .{ .ffmpeg = ffmpeg, .out = out, .width = 64, .height = 48, .uid = std.c.getuid(), .gid = std.c.getgid(), .audio = .{ .format = "lavfi", .source = "sine=frequency=440,arealtime" } });
    for (0..8) |i| {
        @memset(r.frame, @intCast(i * 30));
        r.sent = 0;
        while (r.pending()) {
            try testing.expect(r.send());
            _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 5_000_000 }, null);
        }
        _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 200_000_000 }, null);
    }
    var ending = r.stop(testing.allocator);
    for (0..4000) |_| {
        if (ending.reap()) break;
        _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 5_000_000 }, null);
    }
    const ended = ending.pid <= 0;
    ending.kill();
    try testing.expect(ended);
    const video = try sys.readFile(testing.allocator, out, 4 << 20);
    defer testing.allocator.free(video);
    try testing.expect(std.mem.indexOf(u8, video, "A_AAC") != null);
}

test "as root, ffmpeg runs as the user and the video is theirs" {
    if (std.c.geteuid() != 0) return error.SkipZigTest;
    const ffmpeg = find() orelse return error.SkipZigTest;
    const nobody = 65534;
    var dir_buf: [64]u8 = undefined;
    const dir = sys.testPath(&dir_buf, "record-as-user");
    sys.makeDir(dir);
    defer _ = std.c.rmdir(dir.ptr);
    try testing.expectEqual(@as(c_int, 0), std.c.chmod(dir.ptr, 0o777));
    var path_buf: [96]u8 = undefined;
    const out = try std.fmt.bufPrintSentinel(&path_buf, "{s}/video.mkv", .{dir}, 0);
    defer _ = std.c.unlink(out.ptr);
    var r: Recorder = .{};
    try r.start(testing.allocator, .{ .ffmpeg = ffmpeg, .out = out, .width = 64, .height = 48, .uid = nobody, .gid = nobody });
    @memset(r.frame, 90);
    r.sent = 0;
    while (r.pending()) try testing.expect(r.send());
    var ending = r.stop(testing.allocator);
    for (0..2000) |_| {
        if (ending.reap()) break;
        _ = std.c.nanosleep(&.{ .sec = 0, .nsec = 5_000_000 }, null);
    }
    var st: linux.Statx = undefined;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.statx(linux.AT.FDCWD, out.ptr, 0, .{ .UID = true, .GID = true }, &st)));
    try testing.expectEqual(@as(u32, nobody), st.uid);
    try testing.expectEqual(@as(u32, nobody), st.gid);
}

test "what ffmpeg said becomes a reason a person can act on" {
    try testing.expect(std.mem.indexOf(u8, reason("av_interleaved_write_frame(): No space left on device").?, "disk is full") != null);
    try testing.expect(reason("something odd") == null);
}
